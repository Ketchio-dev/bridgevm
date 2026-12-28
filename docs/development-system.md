# BridgeVM development system

Document status: **Current**

Start with [CONTRIBUTING.md](../CONTRIBUTING.md) for setup and focused checks.
[AGENTS.md](../AGENTS.md) defines the working rules. This guide explains what
results mean, including the evidence labels in older investigations.

## 1. Source-of-truth order

When documents disagree, use this order:

1. `capabilities/windows-hvf.json` — machine-readable capability state,
   release blockers and the exact user-facing wording;
2. `STATUS.md` — current product gate state in prose;
3. the active workstream plan named by that gate;
4. current engine/security guides;
5. dated live evidence;
6. `PLAN.md` and historical bring-up notes.

The registry is first because prose drifts. README, STATUS and the capability
matrix carry generated blocks rendered from it by
`scripts/render-capability-status.py`, which also fails when a retracted claim
reappears in the code or docs it watches. After a registry change, run
`python3 scripts/render-capability-status.py` rather than editing generated
blocks. Only the operator can change `product_state`.

History is preserved. Superseding a document means adding a pointer to the new
source of truth in the document itself; it does not mean deleting useful
observations.

## 2. Making a change

Reproduce the problem, make the smallest useful change and test the user-visible
outcome. Record what changed, why, how you tested it and any limitations in the
commit and [pull request](../.github/PULL_REQUEST_TEMPLATE.md). No separate work
packet or per-change history document is needed.

Run the [focused checks](../CONTRIBUTING.md#checks) before pushing. For build or
CI changes, also run `scripts/check-project.sh --repo`. Leave the app-launch and
disk-image contracts to hosted macOS CI. Release candidates need the complete
`scripts/check-project.sh` and the [release workflow](../.github/workflows/release.yml)
requires a fresh tested commit.

Check the [required jobs](../AGENTS.md#6-pull-requests-and-ci) on the exact PR
head. Use a merge commit, then check the resulting main commit. A failing main
takes priority over new work. Reproduce failures before calling them flaky.

## 3. Interpreting evidence

For new results, use the [contributor evidence guide](contributing/README.md).
Distinguish a deterministic test, one live run and a live gate at its required
sample count. State when a conclusion rests on reading code alone. Earlier
reports use these labels:

| Rung | Evidence | Examples |
| --- | --- | --- |
| E0 | Design | Accepted contract, threat model, or implementation plan |
| E1 | Static | Parser, schema, generated table, package inventory |
| E2 | Deterministic runtime | Unit/integration test with synthetic backend |
| E3 | Host preflight | Real host API/backend initialized without a guest claim |
| E4 | Live guest | Dated guest command, trace, screenshot/frame hash, or shutdown receipt |
| E5 | Release artifact | Packaged/signed/notarized artifact on a clean machine |

Evidence may move a gate only as far as its acceptance criteria allow. E2 TPM
FIFO tests do not clear the E4 Windows TPM enumeration gate; an E4 ad-hoc build
does not clear E5 distribution.

Windows boots and other live guest checks use a local Mac or the
[physical-Mac queue](testing/apple-silicon-live-gates.md), never a public CI
runner. Keep private media and secrets out of results. Test on disposable
clones with separate boot variables, not the original VM.

Keep stateful migrations separate: for example, test a new TPM state format
and a new Secure Boot variable store independently before combining them.

## 4. Lessons from investigations

### Measuring before changing

A performance change needs a number from the code that ships, taken before and
after. Four ways that has gone wrong here, each of which produced a wrong
conclusion until it was caught:

- **Benchmarking a paraphrase.** A `String`-based reimplementation of a
  `Data`-based accumulator reported 869 ms for something that costs 9.8 ms.
  Exercise the shipped type.
- **Reading a cold first call.** `drainLines` measured 3.11 ms once and 0.90 ms
  warm, and the warm figure is what the product pays. Take a distribution.
- **Quoting an absolute where only a ratio holds.** The framebuffer-read
  comparison gave 5.04 ms against 0.97 ms once and 2.38 against 0.53 later; the
  optimisation did not change, the page cache did. Say which part is stable.
- **Fixing a hot path nobody consumes.** A 145x PPM decode improvement was
  real and worthless, because the feed it fed was unread. The change that
  mattered was deleting the feed.

### Checking that a default still resolves

An absolute path written into a default is a claim about the machine, and it
expires silently. Two were already wrong when this was first checked: a UEFI
vars path pinned to `Cellar/qemu/11.0.1` on a machine running 11.0.2, and a
Vulkan ICD under `share/vulkan`, which is a symlink into the headers formula and
contains no ICD. Neither failed loudly; they simply resolved to nothing.

Ask of every absolute default whether the file is there right now. It takes one
loop over the tree and it found both.

An idea that measures negligible is a result, not a failure: record the number
and move on. Several candidates were rejected that way -- a per-window image
reload at 0.037 ms, a forced redraw at 0.79 percent of a core, a store lookup at
0.03 ms, and workspace test parallelism that saved 3.9 s while failing one run
in ten.

### What a deterministic check proves

For the Secure Boot supply-chain and offline varstore boundary, run:

```sh
tests/integration/hvf-secure-boot-provisioning-smoke.sh
```

It checks the pinned firmware digest and build receipt, validates all four
Microsoft ESL payloads, and proves PK-last/idempotent/conflict-safe
provisioning. This is E2 evidence only: it does not test Windows boot or recovery.

## 5. Documentation maintenance

Use the documentation index and in-document status notes to distinguish current
guides from plans, references and dated evidence; no separate catalog is required.
Run `bash scripts/check-documentation-system.sh` to check relative links and
repository paths in tracked documents. The
[checker](../scripts/check-documentation-system.sh) skips archives, handoffs,
history, plans and dated Windows evidence. Check links in those files by hand,
along with `#section` anchors and links in inline code.

Long logs belong in a dated evidence document. Root README and STATUS stay
short. When their detail is still useful, archive the exact old version before
condensing it—as done for the 2026-07-22 documentation rewrite.

### Investigations: iterate in the working tree, commit conclusions

A live investigation moves through hypotheses, and most of them are wrong.
Retracting a published claim is correct and must never be discouraged. What is
wrong is committing each swing separately: the 2026-07-31 `vkCreateInstance`
investigation produced eight `docs(gpu)` commits on one file, adding 425 lines
and deleting 94 to leave 343 — nearly half the churn was the history arguing
with itself, and the useful result was one document.

So, for evidence documents:

- Keep revising the working copy while an investigation is live. Commit when a
  question is settled, not at each turn of reasoning.
- One commit per *conclusion*, not per experiment. "Ruled out X, narrowed to Y"
  is a conclusion; "tried X" is not.
- If a claim in an already-pushed document turns out to be wrong, correct it in
  place and say so plainly in the next commit message. Do not rewrite pushed
  history to hide the error.
- The document itself should read as current findings, not as a diary. Record
  disproven hypotheses because they stop others from repeating the work — but
  as a short "ruled out" section, not as narrative layers.

Status documents follow from this: when an investigation shows that a dated
receipt no longer reproduces, say so in `STATUS.md` next to the claim rather
than leaving the receipt to imply current health.
