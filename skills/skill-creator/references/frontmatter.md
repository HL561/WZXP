# Frontmatter reference (Step 4)

## Fields

| Field | Required | Rules |
|---|---|---|
| `name` | **yes** | hyphen-case: lowercase letters, digits and single hyphens, ≤40 characters, **exactly matching the directory name**. Missing → the loader ignores the whole skill |
| `description` | **yes** | one line, or folded over several with `>` / `\|`. No `<` `>`. Aim 40-300 characters: what it does + when to use it + trigger phrases, Chinese **and** English |
| `emoji` | no | a single emoji, for the UI |
| `requires` | no | CLI tools it depends on, comma-separated or a YAML list. **Hard dependencies only**: declared but absent, the assistant tells the user instead of retrying. Optional ones go in the body |
| `os` | no | platform filter. Omit it entirely for a cross-platform skill (absent = no filtering); set it only when genuinely limited, `windows` / `linux` / `darwin` |

## Different clients accept different keys - do not copy blindly

- **WZXP** parses only `name` / `description` / `emoji` / `requires` / `os` and silently
  ignores everything else. It does **not** accept metadata nested under
  `metadata: { ... }` - fields stay flat at the top level.
- **CodeBuddy / Claude-family** clients use `display_name`, `description_zh`,
  `description_en`, `agent_created`, `allowed-tools`, `version`, `license`. Those do
  nothing on WZXP; conversely `emoji` and `requires` do nothing there.
- A skill installed from a marketplace may carry extra keys and still work (they are
  ignored), but do not copy them into your own. For a Chinese explanation write it into
  `description` and the body.

For cross-platform distribution take the intersection: `name` + `description`
(+ optional `emoji`) - the set every loader accepts.

## Practical notes

- `description` is L1: it is in the system prompt every turn. Every extra sentence
  costs tokens on every request.
- Trigger phrases matter more than prose: put the user's likely verbatim words in,
  in both languages ("写个技能", "create a skill"). A skill that never triggers is
  usually a `description` problem, not a body problem.
- A skill that triggers too often has a `description` that is too broad - narrow the
  scenarios and state the "do not use" cases in the body.
- Chinese in the file must be UTF-8 **without** BOM and LF endings. Writing Chinese
  through a cmd `>` redirect stores GBK and produces mojibake; use the file-writing
  tool or Python with `encoding="utf-8", newline="\n"`.
- A BOM makes some parsers miss the leading `---`, which silently drops the whole
  frontmatter. `check_skill.py` flags it as an ERROR.
