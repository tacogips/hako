-- Hako search: literal quoting, strict conjunction and merge semantics.
--
-- The definitions above `-- PROOFS` are the specification of what the Odin builder in
-- search/text.odin (fts_phrase, fts_and) and the merge in search/search.odin (admit)
-- must compute. They are written independently of the Odin code. The theorems cover the
-- model only. SQLite tokenization, BM25, floating point order, C memory safety and the
-- correspondence between this model and the Odin source are NOT proved here. They are
-- covered by tests and review (see search/implementation.md).

set_option linter.unusedSimpArgs false
set_option linter.unusedVariables false

/-! ## Literal quoting -/

/-- Doubles every double quote, the only escape of an FTS5 quoted phrase. -/
def quote : List Char → List Char
  | [] => []
  | c :: cs => (if c = '"' then ['"', '"'] else [c]) ++ quote cs

/-- A phrase: opening quote, escaped body, closing quote. -/
def phrase (t : List Char) : List Char := '"' :: (quote t ++ ['"'])

/-- The five characters of " AND ". The builder is the only source of operators. -/
def andSep : List Char := [' ', 'A', 'N', 'D', ' ']

/-- Independent reader of a quoted body. The Boolean says that the previous character was
a quote, which is either half of an escape or the closing quote. Result: decoded body and
the remainder after the closing quote. -/
def readBody : Bool → List Char → List Char × List Char
  | false, [] => ([], [])
  | true, [] => ([], [])
  | false, c :: rest =>
      if c = '"' then readBody true rest
      else ((c :: (readBody false rest).1), (readBody false rest).2)
  | true, c :: rest =>
      if c = '"' then (('"' :: (readBody false rest).1), (readBody false rest).2)
      else ([], c :: rest)

/-- Reader that only decodes, for the round trip. -/
def unq : Bool → List Char → List Char
  | _, [] => []
  | false, c :: rest => if c = '"' then unq true rest else c :: unq false rest
  | true, c :: rest => if c = '"' then '"' :: unq false rest else c :: unq false rest

/-- Checks that every quote in the body is half of an escaped pair. -/
def wf : Bool → List Char → Bool
  | pending, [] => !pending
  | false, c :: rest => if c = '"' then wf true rest else wf false rest
  | true, c :: rest => if c = '"' then wf false rest else false

/-! ## Strict conjunction as a token stream -/

inductive Tok where
  | phrase (body : List Char)
  | and

/-- Tokens after the first term: AND, phrase, AND, phrase ... -/
def tail : List (List Char) → List Tok
  | [] => []
  | u :: us => Tok.and :: Tok.phrase u :: tail us

/-- One phrase per term joined by AND. No terms, no expression. -/
def build : List (List Char) → List Tok
  | [] => []
  | t :: ts => Tok.phrase t :: tail ts

def phrases : List Tok → List (List Char)
  | [] => []
  | Tok.phrase b :: r => b :: phrases r
  | Tok.and :: r => phrases r

def countAnd : List Tok → Nat
  | [] => 0
  | Tok.phrase _ :: r => countAnd r
  | Tok.and :: r => 1 + countAnd r

def render : List Tok → List Char
  | [] => []
  | Tok.phrase b :: r => phrase b ++ render r
  | Tok.and :: r => andSep ++ render r

/-! ## Merge -/

/-- First occurrences, in order, of keys not already seen. -/
def dedupAcc (seen : List Nat) : List Nat → List Nat
  | [] => []
  | x :: xs => if x ∈ seen then dedupAcc seen xs else x :: dedupAcc (x :: seen) xs

/-- Specification: the bounded prefix of the first occurrences in stage order. -/
def merge (limit : Nat) (stages : List (List Nat)) : List Nat :=
  (dedupAcc [] stages.flatten).take limit

/-- Only eligible keys (scope, kind and page filters) enter the merge. -/
def mergeE (p : Nat → Bool) (limit : Nat) (stages : List (List Nat)) : List Nat :=
  (dedupAcc [] (stages.flatMap fun l => l.filter p)).take limit

/-- Model of the incremental loop in `admit`: newest first, stop when full. -/
def impl (limit : Nat) (acc : List Nat) : List Nat → List Nat
  | [] => acc.reverse
  | x :: xs =>
      if limit ≤ acc.length then acc.reverse
      else if x ∈ acc then impl limit acc xs
      else impl limit (x :: acc) xs

/-- Invalid input yields no results at all. -/
def guarded (valid : Bool) (limit : Nat) (stages : List (List Nat)) : List Nat :=
  if valid then merge limit stages else []

/-! ## Substring needles -/

/-- Needles of the substring stage (`wants_term_needles` and `substring_stage` in
search/search.odin). The whole trimmed text comes first. In relaxed mode the distinct terms
follow, unless the whole text already is the one distinct term. A repeated term such as
"foo  FOO" has one distinct term and a whole text that differs from it, so that term must
still be a needle. -/
def needles (relaxed : Bool) (whole : List Char) (terms : List (List Char)) : List (List Char) :=
  match relaxed, terms with
  | true, [t] => if t = whole then [whole] else [whole, t]
  | true, t :: u :: rest => whole :: t :: u :: rest
  | _, _ => [whole]

-- PROOFS

/-! ### Quoting -/

theorem unq_quote (s : List Char) : unq false (quote s) = s := by
  induction s with
  | nil => simp [quote, unq]
  | cons c cs ih =>
    by_cases h : c = '"'
    · simp [quote, unq, h, ih]
    · simp [quote, unq, h, ih]

theorem wf_quote (s : List Char) : wf false (quote s) = true := by
  induction s with
  | nil => simp [quote, wf]
  | cons c cs ih =>
    by_cases h : c = '"'
    · simp [quote, wf, h, ih]
    · simp [quote, wf, h, ih]

/-- The closing quote is the only unpaired quote: whatever the body contains, the reader
stops exactly there, decodes the original term and leaves the rest untouched. A term
therefore cannot end its phrase early or smuggle an operator into the expression. -/
theorem readBody_quote (t : List Char) :
    ∀ rest : List Char, (rest = [] ∨ ∃ c r, rest = c :: r ∧ c ≠ '"') →
      readBody false (quote t ++ '"' :: rest) = (t, rest) := by
  induction t with
  | nil =>
    intro rest hrest
    rcases hrest with h | ⟨c, r, h, hc⟩
    · subst h
      simp [quote, readBody]
    · subst h
      simp [quote, readBody, hc]
  | cons c cs ih =>
    intro rest hrest
    by_cases h : c = '"'
    · simp [quote, readBody, h, ih rest hrest]
    · simp [quote, readBody, h, ih rest hrest]

theorem phrase_shape (t : List Char) : phrase t = '"' :: (quote t ++ ['"']) := rfl

/-! ### Conjunction -/

theorem phrases_tail (us : List (List Char)) : phrases (tail us) = us := by
  induction us with
  | nil => simp [tail, phrases]
  | cons u us ih => simp [tail, phrases, ih]

theorem countAnd_tail (us : List (List Char)) : countAnd (tail us) = us.length := by
  induction us with
  | nil => simp [tail, countAnd]
  | cons u us ih => simp [tail, countAnd, ih] <;> omega

/-- Exactly one phrase per term, in order. -/
theorem build_phrases (ts : List (List Char)) : phrases (build ts) = ts := by
  cases ts with
  | nil => simp [build, phrases]
  | cons t ts => simp [build, phrases, phrases_tail]

/-- Exactly one AND between neighbours and no other operator token. -/
theorem build_ands (ts : List (List Char)) : countAnd (build ts) = ts.length - 1 := by
  cases ts with
  | nil => simp [build, countAnd]
  | cons t ts => simp [build, countAnd, countAnd_tail]

/-- A blank query (no terms) builds no expression. -/
theorem build_blank : build [] = [] := rfl

theorem render_tail_head (us : List (List Char)) :
    render (tail us) = [] ∨ ∃ r, render (tail us) = ' ' :: r := by
  cases us with
  | nil => left; simp [tail, render]
  | cons u us => right; exact ⟨['A', 'N', 'D', ' '] ++ (phrase u ++ render (tail us)), by simp [tail, render, andSep]⟩

/-- The rendered expression read back: the first phrase decodes to its term and what
follows is exactly the rendering of the remaining tokens, starting with a separator. -/
theorem first_phrase_parses (t : List Char) (ts : List (List Char)) :
    readBody false (quote t ++ '"' :: render (tail ts)) = (t, render (tail ts)) := by
  apply readBody_quote
  rcases render_tail_head ts with h | ⟨r, h⟩
  · exact Or.inl h
  · exact Or.inr ⟨' ', r, h, by decide⟩

/-! ### Merge -/

theorem merge_zero (stages : List (List Nat)) : merge 0 stages = [] := by
  simp [merge]

theorem merge_length (limit : Nat) (stages : List (List Nat)) :
    (merge limit stages).length ≤ limit := by
  unfold merge
  rw [List.length_take]
  exact Nat.min_le_left _ _

theorem guarded_invalid (limit : Nat) (stages : List (List Nat)) :
    guarded false limit stages = [] := by
  simp [guarded]

theorem dedupAcc_mem : ∀ (xs seen : List Nat) (y : Nat), y ∈ dedupAcc seen xs → y ∈ xs := by
  intro xs
  induction xs with
  | nil => intro seen y h; simp [dedupAcc] at h
  | cons x xs ih =>
    intro seen y h
    by_cases hx : x ∈ seen
    · simp [dedupAcc, hx] at h
      exact List.mem_cons_of_mem x (ih seen y h)
    · simp [dedupAcc, hx] at h
      rcases h with h | h
      · simp [h]
      · exact List.mem_cons_of_mem x (ih (x :: seen) y h)

theorem dedupAcc_not_seen : ∀ (xs seen : List Nat) (y : Nat), y ∈ dedupAcc seen xs → y ∉ seen := by
  intro xs
  induction xs with
  | nil => intro seen y h; simp [dedupAcc] at h
  | cons x xs ih =>
    intro seen y h
    by_cases hx : x ∈ seen
    · simp [dedupAcc, hx] at h
      exact ih seen y h
    · simp [dedupAcc, hx] at h
      rcases h with h | h
      · subst h; exact hx
      · intro hy
        exact ih (x :: seen) y h (List.mem_cons_of_mem x hy)

/-- No key appears twice. -/
theorem dedupAcc_nodup : ∀ (xs seen : List Nat), (dedupAcc seen xs).Nodup := by
  intro xs
  induction xs with
  | nil => intro seen; simp [dedupAcc]
  | cons x xs ih =>
    intro seen
    by_cases hx : x ∈ seen
    · simp [dedupAcc, hx, ih seen]
    · have hn : x ∉ dedupAcc (x :: seen) xs := fun h => dedupAcc_not_seen xs (x :: seen) x h (by simp)
      simp [dedupAcc, hx, ih (x :: seen), hn]

theorem merge_nodup (limit : Nat) (stages : List (List Nat)) : (merge limit stages).Nodup := by
  unfold merge
  exact List.Nodup.sublist (List.take_sublist ..) (dedupAcc_nodup _ _)

/-- Scope and page soundness: every result satisfies the eligibility predicate, so keys
outside the requested scope, kind or page never surface, whatever the stage lists hold. -/
theorem mergeE_sound (p : Nat → Bool) (limit : Nat) (stages : List (List Nat)) :
    ∀ y ∈ mergeE p limit stages, p y = true := by
  intro y hy
  unfold mergeE at hy
  have h1 := dedupAcc_mem _ _ y (List.mem_of_mem_take hy)
  simp [List.mem_flatMap, List.mem_filter] at h1
  rcases h1 with ⟨l, _, _, hp⟩
  exact hp

/-- Earlier stages come first: the output for `a ++ b` begins with the output for `a`. -/
theorem dedupAcc_append_prefix :
    ∀ (xs ys seen : List Nat), ∃ zs, dedupAcc seen (xs ++ ys) = dedupAcc seen xs ++ zs := by
  intro xs ys
  induction xs with
  | nil => intro seen; exact ⟨dedupAcc seen ys, by simp [dedupAcc]⟩
  | cons x xs ih =>
    intro seen
    by_cases h : x ∈ seen
    · simpa [dedupAcc, h] using ih seen
    · obtain ⟨zs, hz⟩ := ih (x :: seen)
      exact ⟨zs, by simp [dedupAcc, h, hz]⟩

/-- The incremental loop equals the specification: first occurrences, capped at limit. -/
theorem impl_spec (limit : Nat) :
    ∀ (xs acc : List Nat), acc.length ≤ limit →
      impl limit acc xs = acc.reverse ++ (dedupAcc acc xs).take (limit - acc.length) := by
  intro xs
  induction xs with
  | nil => intro acc _; simp [impl, dedupAcc]
  | cons x xs ih =>
    intro acc hacc
    by_cases hfull : limit ≤ acc.length
    · have h0 : limit - acc.length = 0 := by omega
      simp [impl, hfull, h0]
    · by_cases hmem : x ∈ acc
      · simpa [impl, dedupAcc, hfull, hmem] using ih acc hacc
      · have hlt : acc.length < limit := by omega
        have h1 := ih (x :: acc) (by simp; omega)
        obtain ⟨k, hk⟩ : ∃ k, limit - acc.length = k + 1 := ⟨limit - acc.length - 1, by omega⟩
        have hk' : limit - (x :: acc).length = k := by simp only [List.length_cons]; omega
        rw [show impl limit acc (x :: xs) = impl limit (x :: acc) xs by simp [impl, hfull, hmem]]
        rw [h1, show dedupAcc acc (x :: xs) = x :: dedupAcc (x :: acc) xs by simp [dedupAcc, hmem]]
        rw [hk, hk']
        simp

theorem impl_eq_merge (limit : Nat) (stages : List (List Nat)) :
    impl limit [] stages.flatten = merge limit stages := by
  have h := impl_spec limit stages.flatten [] (by simp)
  simpa [merge] using h

/-! ### Substring needles -/

/-- Strict mode searches for the whole literal only. -/
theorem needles_strict (whole : List Char) (ts : List (List Char)) :
    needles false whole ts = [whole] := by
  cases ts <;> rfl

/-- A repeated relaxed term has one distinct term. It is a needle of its own. -/
theorem needles_repeat (whole t : List Char) (h : t ≠ whole) :
    needles true whole [t] = [whole, t] := by
  show (if t = whole then [whole] else [whole, t]) = [whole, t]
  exact ite_eq_right h

/-- When the whole text is the one term, there is no second needle. -/
theorem needles_single (whole : List Char) :
    needles true whole [whole] = [whole] := by
  show (if whole = whole then [whole] else [whole, whole]) = [whole]
  exact ite_eq_left rfl

/-- Several distinct terms are all needles after the whole text. -/
theorem needles_multi (whole t u : List Char) (rest : List (List Char)) :
    needles true whole (t :: u :: rest) = whole :: t :: u :: rest := rfl

/-- In relaxed mode no distinct term is skipped: each is a needle (or is the whole text,
which always is one). -/
theorem needles_cover (whole x : List Char) (ts : List (List Char)) (hx : x ∈ ts) :
    x ∈ needles true whole ts := by
  match ts, hx with
  | [], hx => exact absurd hx (by simp)
  | [t], hx =>
    have hxt : x = t := by simpa using hx
    rw [hxt]
    show t ∈ (if t = whole then [whole] else [whole, t])
    split
    · rename_i h
      first
        | simp [h]
        | exact List.mem_singleton.mpr h
    · simp
  | t :: u :: rest, hx =>
    show x ∈ whole :: t :: u :: rest
    exact List.mem_cons_of_mem whole hx
