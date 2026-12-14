// Hako search index: independent model of mutation visibility and scoping.
//
// `rows` is the authoritative stored table. `posts` models what both FTS indexes hold:
// exactly one posting per stored row. The two are updated by separate formulas, and
// `safe` relates them. A mutation that forgets a posting (stale word), keeps an orphan, or
// answers a probe from the wrong scope, kind or page breaks `safe`.
//
// The domain is finite: two scopes, three kinds (page, message, document), ids that
// collide across scopes and kinds, pages 0 and 1, and three words. Page records use ids
// "0" and "1" and must carry the matching page. Documents have page 0. Rejected inputs
// (a page record whose page disagrees with its id, a document with page 1, or a rebuild
// batch with a foreign or duplicate key) leave every value unchanged. Every step records its
// operation and inputs in the post-state so a driver can replay it on the real index.
module index {
  type Key = { scope: str, kind: str, id: str }
  type Row = { page: int, word: str }
  type Item = { scope: str, kind: str, id: str, page: int, word: str }

  val SCOPES = Set("s1", "s2")
  val KINDS = Set("page", "message", "document")
  val WORDS = Set("old", "new", "mid")
  val PAGES = Set(0, 1)
  // -1 means no page filter.
  val PROBES = Set(-1, 0, 1)

  // The id "0" exists in every kind, so one id collides across kinds as well as scopes.
  def idsOf(kd: str): Set[str] =
    if (kd == "page") Set("0", "1") else if (kd == "document") Set("0", "d1") else Set("0", "m1", "m2")
  def pageOf(i: str): int = if (i == "1") 1 else 0
  // A page record carries the page of its id, a document has page 0, a message any page.
  def pagesOf(kd: str, i: str): Set[int] =
    if (kd == "page") Set(pageOf(i)) else if (kd == "document") Set(0) else PAGES
  def keyOf(it: Item): Key = { scope: it.scope, kind: it.kind, id: it.id }
  def rowOf(it: Item): Row = { page: it.page, word: it.word }

  var rows: Key -> Row
  var posts: Set[Item]
  var op: str
  var scope: str
  var kind: str
  var id: str
  var page: int
  var word: str
  var batch: List[Item]
  var accepted: bool

  action init = all {
    rows' = Map(),
    posts' = Set(),
    op' = "init",
    scope' = "",
    kind' = "",
    id' = "",
    page' = 0,
    word' = "",
    batch' = List(),
    accepted' = true,
  }

  // Insert, replace and move: the same key may change page and word.
  action upsertOk = {
    nondet s = SCOPES.oneOf()
    nondet kd = KINDS.oneOf()
    nondet i = idsOf(kd).oneOf()
    nondet p = pagesOf(kd, i).oneOf()
    nondet w = WORDS.oneOf()
    val k = { scope: s, kind: kd, id: i }
    all {
      rows' = rows.put(k, { page: p, word: w }),
      posts' = posts.filter(x => keyOf(x) != k).union(Set({ scope: s, kind: kd, id: i, page: p, word: w })),
      op' = "upsert",
      scope' = s,
      kind' = kd,
      id' = i,
      page' = p,
      word' = w,
      batch' = List(),
      accepted' = true,
    }
  }

  // A page record whose page disagrees with its id is rejected without any change.
  action upsertBad = {
    nondet s = SCOPES.oneOf()
    nondet i = Set("0", "1").oneOf()
    nondet p = PAGES.exclude(Set(pageOf(i))).oneOf()
    nondet w = WORDS.oneOf()
    all {
      rows' = rows,
      posts' = posts,
      op' = "upsert",
      scope' = s,
      kind' = "page",
      id' = i,
      page' = p,
      word' = w,
      batch' = List(),
      accepted' = false,
    }
  }

  // A document with a nonzero page is rejected without any change.
  action upsertBadDoc = {
    nondet s = SCOPES.oneOf()
    nondet i = Set("0", "d1").oneOf()
    nondet w = WORDS.oneOf()
    all {
      rows' = rows,
      posts' = posts,
      op' = "upsert",
      scope' = s,
      kind' = "document",
      id' = i,
      page' = 1,
      word' = w,
      batch' = List(),
      accepted' = false,
    }
  }

  // Present or absent keys alike: removing a missing key succeeds and changes nothing.
  action removeAny = {
    nondet s = SCOPES.oneOf()
    nondet kd = KINDS.oneOf()
    nondet i = idsOf(kd).oneOf()
    val k = { scope: s, kind: kd, id: i }
    all {
      rows' = rows.keys().exclude(Set(k)).mapBy(x => rows.get(x)),
      posts' = posts.filter(x => keyOf(x) != k),
      op' = "remove",
      scope' = s,
      kind' = kd,
      id' = i,
      page' = 0,
      word' = "",
      batch' = List(),
      accepted' = true,
    }
  }

  // Replaces exactly one (scope, kind) partition. An empty batch clears it. A batch with a
  // foreign scope or kind, or a duplicate key, is rejected as a whole.
  action rebuild = {
    nondet s = SCOPES.oneOf()
    nondet kd = KINDS.oneOf()
    nondet n = 0.to(2).oneOf()
    nondet a_s = SCOPES.oneOf()
    nondet a_k = KINDS.oneOf()
    nondet a_i = idsOf(a_k).oneOf()
    nondet a_p = pagesOf(a_k, a_i).oneOf()
    nondet a_w = WORDS.oneOf()
    nondet b_s = SCOPES.oneOf()
    nondet b_k = KINDS.oneOf()
    nondet b_i = idsOf(b_k).oneOf()
    nondet b_p = pagesOf(b_k, b_i).oneOf()
    nondet b_w = WORDS.oneOf()
    val a = { scope: a_s, kind: a_k, id: a_i, page: a_p, word: a_w }
    val b = { scope: b_s, kind: b_k, id: b_i, page: b_p, word: b_w }
    val items = if (n == 0) List() else if (n == 1) List(a) else List(a, b)
    val inPartition = items.foldl(true, (ok, it) => ok and it.scope == s and it.kind == kd)
    val valid = inPartition and (n < 2 or keyOf(a) != keyOf(b))
    val keptRows = rows.keys().filter(k => not(k.scope == s and k.kind == kd)).mapBy(k => rows.get(k))
    val keptPosts = posts.filter(x => not(x.scope == s and x.kind == kd))
    all {
      rows' = if (valid) items.foldl(keptRows, (m, it) => m.put(keyOf(it), rowOf(it))) else rows,
      posts' = if (valid) items.foldl(keptPosts, (acc, it) => acc.union(Set(it))) else posts,
      op' = "rebuild",
      scope' = s,
      kind' = kd,
      id' = "",
      page' = 0,
      word' = "",
      batch' = items,
      accepted' = valid,
    }
  }

  // A read changes nothing. The replay still probes every key and query after it.
  action readOnly = all {
    rows' = rows,
    posts' = posts,
    op' = "read",
    scope' = "",
    kind' = "",
    id' = "",
    page' = 0,
    word' = "",
    batch' = List(),
    accepted' = true,
  }

  action step = any {
    upsertOk,
    upsertBad,
    upsertBadDoc,
    removeAny,
    rebuild,
    readOnly,
  }

  // Ids visible for a word in one scope and kind, read from the stored table.
  def viaRows(s: str, kd: str, w: str, pf: int): Set[str] =
    rows.keys().filter(k =>
      k.scope == s and k.kind == kd and rows.get(k).word == w and (pf < 0 or rows.get(k).page == pf)
    ).map(k => k.id)

  // The same question answered from the postings.
  def viaPosts(s: str, kd: str, w: str, pf: int): Set[str] =
    posts.filter(x =>
      x.scope == s and x.kind == kd and x.word == w and (pf < 0 or x.page == pf)
    ).map(x => x.id)

  // Independent of the transition definitions above.
  val safe = and {
    // Each stored row has exactly one posting carrying its current page and word.
    rows.keys().forall(k =>
      posts.filter(x => keyOf(x) == k).size() == 1 and
      posts.filter(x => keyOf(x) == k).forall(x => rowOf(x) == rows.get(k))
    ),
    // No orphan postings: nothing stale survives a replace, move, remove or rebuild.
    posts.forall(x => rows.keys().contains(keyOf(x))),
    // Filtered word membership agrees for every scope, kind, word and page probe.
    SCOPES.forall(s => KINDS.forall(kd => WORDS.forall(w => PROBES.forall(pf =>
      viaRows(s, kd, w, pf) == viaPosts(s, kd, w, pf)
    )))),
    // Keys and values stay inside the finite domain.
    rows.keys().forall(k =>
      SCOPES.contains(k.scope) and KINDS.contains(k.kind) and idsOf(k.kind).contains(k.id) and
      pagesOf(k.kind, k.id).contains(rows.get(k).page) and WORDS.contains(rows.get(k).word)
    ),
  }
}
