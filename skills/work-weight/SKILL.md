---
name: work-weight
description: >-
  일의무게 (Work Weight). Decides by building two weights and comparing
  them. Activates when the user says "일의무게" or "work weight", or asks
  to decide, choose, weigh a tradeoff, or asks "should we ...?", "A or B?",
  "do it or not?", "지금 할까 나중에 할까", "어느 쪽이 나을까".
---

# 일의무게 (Work Weight)

결정할 때 두 개의 무게를 만들어 저울에 올리고, 균형을 찾아 하나로 결정한다.
Build two weights, put them on a scale, find the balance, and decide.

## When to use

Any decision with a real tradeoff: do vs. don't, A vs. B, now vs. later,
build vs. buy. Skip it for choices that are trivial or already settled.

## Steps

1. **Frame.** State the decision in one sentence and name the two sides:
   - Do it / Don't do it (not doing it is a side with its own costs), or
   - Option A / Option B.
2. **Fill both weights.** For each side list concrete items. Cover benefits,
   costs, risks, reversibility, time, and who is affected. Give each item a
   score from 1 (light) to 5 (heavy). Each item is a reason to pick that
   side, so the cost of one side is a reason for the other. Count the cost
   of doing nothing.
3. **Sum.** Add up each side.
4. **Find the balance.**
   - Can a smaller or staged version shift the scale?
   - Is one side dominated by a single heavy item?
   - Is that item a fact or a guess? Check it if it is cheap to check.
5. **Evaluate uncertainty.** Name the one item that would flip the decision
   if it were wrong, and how likely that is.
6. **Decide.** Pick the heavier side, or the staged variant from step 4.
   If the totals are within 1-2 points, prefer the more reversible side.

## Rules

- Items are concrete ("adds 2 days of work"), never vague ("complexity").
- Do not score the same fact twice on one side.
- Score what happens, not what you prefer. Write both sides before summing.
- Facts you can look up should be looked up, not guessed.

## Output template

```
### Decision: <one sentence framing>

| <Side 1> (item) | score |
|---|---|
| ... | n |

| <Side 2> (item) | score |
|---|---|
| ... | n |

**Totals:** <Side 1> = X, <Side 2> = Y
**Balance:** <staging idea, dominant item, what would flip it>

**Decision:** <one line>
**Reason:** <one line>
```

## Example

Decision: add caching to the report endpoint now, or later?
Each item is a reason to pick that side.

| Add now (item) | score |
|---|---|
| Report page is slow for every user today | 4 |
| Fix gets costlier as load grows | 2 |

| Wait (item) | score |
|---|---|
| Cache invalidation bugs risk stale data | 3 |
| Saves about 2 days this week | 2 |
| Real traffic data would show what to cache | 2 |
| Easy to add later, code is isolated | 2 |

**Totals:** Add now = 6, Wait = 9
**Balance:** Wait leads, but by many light items, and "need traffic data" is
a guess we can check. A staged version, caching only the slowest query for
half a day, takes most of the "now" weight with little stale-data risk. If
measured traffic shows the slowness is rare, waiting wins outright.

**Decision:** Cache only the slowest query now; defer the rest.
**Reason:** It removes the heaviest cost (slow page) while avoiding the
heaviest risk (stale data) and stays easy to extend.
