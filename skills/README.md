# Skills

Reusable Claude Code skills for Floaterm. One folder per skill, each with a
`SKILL.md`.

## Install

Symlink a skill into your Claude Code skills directory:

```sh
mkdir -p ~/.claude/skills
ln -s "$(pwd)/work-weight" ~/.claude/skills/work-weight
```

Run that from this `skills/` folder. Restart Claude Code to pick it up.

## Skills

| Skill | What it does |
|---|---|
| [work-weight](work-weight/SKILL.md) | 일의무게. Builds two weights (do vs. don't, A vs. B), compares them, and decides. |
