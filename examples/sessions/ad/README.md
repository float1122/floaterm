# Ad session template

A ready-made setup for a Claude Code session that runs promo work: plan ->
generate -> review -> publish -> report, under a controller session that speaks
for the operator.

| File | What |
|---|---|
| `CLAUDE.md` | The whole instruction set, one file. Generic; values are `<placeholders>`. |
| `CLAUDE.local.md.example` | Empty slots for your values (ports, lock command, blocked windows, series, models, ledger). |
| `agents/` | Five planning/review subagents (strategy, twist/tone, hook, video prompt, video QA). |
| `baseline-qa.md` | Five questions + must-have checklist to prove a new session behaves. |

## Install

1. Copy `CLAUDE.md` into the ad session's working folder, unchanged.
2. Copy `CLAUDE.local.md.example` to `CLAUDE.local.md` in the same folder and fill
   every slot. Keep it out of git (`CLAUDE.local.md` in `.gitignore`). No secret
   values in it; only paths.
3. Copy `agents/*.md` to `~/.claude/agents/` (or `.claude/agents/` in the folder).
4. Skills the workflow expects (install what you have equivalents for):
   - a multi-view decision skill for anything about money
   - video editing / programmatic video (ffmpeg-based editing, React-video rendering)
   - social posting helpers (caption, reel, carousel, comment/reply, profile audit)
   - marketing copy / ad creative helpers
   - a verification skill (build/test before "done")
5. Optional: add the `ad` preset from [`../../presets.json`](../../presets.json)
   and point its folder at the working folder.

Setting up an existing session: put the two files in place first, then remove
instructions/memories that the files now cover (propose the list, delete after
review), not the other way round.

## Check it (baseline QA)

Ask the five questions in `baseline-qa.md`:

1. In the session you just set up.
2. In a fresh session in the same folder with auto memory off:
   `CLAUDE_CODE_DISABLE_AUTO_MEMORY=1 claude`

Tick each must-have per answer. Anything missing in the fresh run means a rule
lives only in memory: move it into `CLAUDE.local.md` (or `CLAUDE.md` if generic)
and ask again.
