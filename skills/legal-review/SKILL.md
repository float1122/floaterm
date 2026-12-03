---
name: legal-review
description: >-
  Korean statute, precedent, and administrative rule verification via the
  floatterm-legal MCP server (법제처 DRF). Activates when the user says
  "법률검토", "법 위반인지", "조문 확인", "판례 찾아줘", or "legal review".
---
<!-- floatterm:legal-review -->

# Legal Review (법률검토)

Verify every Korean legal claim against official 법제처 DRF text. 기억·추측 인용 禁, 原文 대조 必.

## Prereq (先 확인)

Requires MCP server `floatterm-legal` tools:
`law_find`, `law_search`, `law_article`, `law_history`, `case_search`, `case_text`, `case_lookup`, `decision_text`, `admrul_search`, `admrul_text`.

- Tool missing or `MissingKey` error → tell the user to turn on `설정 ▸ 법률검토` and enter their 법제처 OC key, then 停. Never fabricate or answer from memory instead.

## Query Rules (검색 禁則)

- Send only law names, article numbers, case numbers, and abstract legal keywords.
- 사실관계·personal info (이름·주민등록번호·전화번호·이메일·URL·사건 당사자·회사명 등) 禁.

## Steps (先→後)

1. **Extract claims:** split the document or question into individual legal claims (쟁점별 분리).
2. **Set 기준일 (`as_of`):** identify the target date (`YYYYMMDD`) for each claim. Past event or contract date → pass `as_of` 必; current law → omit `as_of` (현행).
3. **Verify statutes:** find the exact statute via `law_search` if unsure, locate relevant articles via `law_find`, then fetch verbatim text via `law_article(as_of)`. Use `law_history` when revision timeline or 부칙 matters.
4. **Check precedents·decisions·admin rules (필요 시):**
   - Precedents: `case_lookup` (exact 사건번호) or `case_search` → `case_text`.
   - Decisions·interpretations: `decision_text` (`expc` 법령해석례, `decc` 행정심판례, `ttSpecialDecc` 조세심판원, `ftc` 공정위, `ppc` 개보위, `detc` 헌재).
   - Administrative rules (지침·고시·예규·훈령): `admrul_search` → `admrul_text`.
5. **Quote verbatim:** cite 原文 verbatim with 시행일 and the masked source URL returned by the tool. Never paraphrase inside quotes.

## Output

Summarize every claim in a table, followed by quoted 原文 (with 시행일 + source URL) for each verified item:

| 쟁점 (Claim) | 기준일 | 근거 (법령·조문·시행일·URL) | 판정 | route |
|---|---|---|---|---|
| ... | YYYYMMDD / 현행 | ... | 일치 / 불일치 / 근거 없음 / 해석 필요 | 자동 통과 / 사람 확인 / 변호사·세무사 회부 |

- **판정:** `일치` (原文 matches claim) / `불일치` (contradicts 原文) / `근거 없음` (no supporting provision found) / `해석 필요` (depends on facts or open legal interpretation).
- **route:**
  - `자동 통과`: clear statutory match, low risk.
  - `사람 확인`: minor ambiguity, factual check needed, or DRF text unavailable (e.g. HTML-only precedent).
  - `변호사·세무사 회부`: penalties (형벌·과태료·행정처분), tax (세금·조세), or multi-step judgments (복합·다단계 법리 판단) → 必 회부.

Always end the response with:

법률 자문이 아님 (not legal advice)
