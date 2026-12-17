# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A hands-on textbook for the six Kubestronaut certifications (KCNA, KCSA, CKAD, CKA, CKS, and the CKNE). Parts I to IV (Chapters 01 to 36) cover the first five; Parts V to X (Chapters 37 to 71) cover the CKNE, starting from zero networking knowledge (Part V, "Networking from zero"); Part XI (72 to 74) is exam readiness for all six. All the CKNE chapters are written (37 to 71), and the `ckne` mock; the `ckne2` mock is not yet. Each chapter is Markdown text plus a self-checking, resettable lab that runs against a kind cluster (or, in Part V, the netlab container). Chapter labs run step by step like KodeKloud's: `make lab` shows task 1, `make check` checks only the current task and moves on when it is correct. Each Part of the book ends with a mock exam (`mock-exams/`, e.g. `part1` for Chapters 02 to 06), and those mocks, plus a few timed warm-ups inside chapters (Chapter 03 `final`), are exam style like killer.sh: weighted `Question N | Title` items with a `Use context:` line, answer files under `/tmp/kbook/<lab>/<question>/`, all scored at once. Either way, a task is all-or-nothing: one check per task, no partial credit. `ROADMAP.md` holds the full chapter plan, lab tiers, and the chapter definition of done; `docs/` holds the author rules (`style-guide.md`, `chapter-template.md`, `lab-authoring.md`, `coverage-matrix.md`, and per-chapter plans in `docs/plans/`). Read `docs/lab-authoring.md` before touching any lab script: its rules are enforced by CI.

All tooling is bash + `make` (the Makefile sets `SHELL := /usr/bin/env bash`), so run it from Linux/WSL, not PowerShell.

## Commands

Chapter targets take `CH=<number>`; multi-part labs also take `PART=<part>` (the first part in `LAB_PARTS` is the default).

```bash
make cluster [PROFILE=cilium]  # build the kind cluster "kbook" on a profile (default calico) and its safety marker
make cluster-status|cluster-fresh|cluster-delete
make netlab|shell|netlab-down   # Part V: the netlab container, and a shell inside it
make lab|verify|reset|solve|teardown CH=4 [PART=b1]
make check|question|skip CH=4 [PART=b1]   # step-by-step runner (tools/step.sh)
make mock|mock-score|mock-reset|mock-solve|mock-teardown EXAM=part1
make mock-test EXAM=part1    # full CI loop for one mock exam; make test-mocks runs every Tier 1 mock
make test CH=3 [PART=b1]     # full CI loop for one chapter (needs the cluster)
make test-tier1 [PROFILES="nocni cilium"]   # loop over every Tier 1 chapter (or those on the given profiles)
make test-tier0              # loop over every Part V (netlab) chapter, 10 to 15 minutes
make lint                    # shellcheck + yamllint + markdownlint-cli2
make questions               # render questions.yaml into chapter files
make questions-check         # fail if a chapter file is stale vs. its questions.yaml
make test-harness            # tests the lab framework against tools/testdata/fake-kubectl.py (no cluster)
make test-render             # unit tests for tools/render-questions.py
make quiz EXAM=kcna          # timed multiple-choice practice exam (tools/quiz.py); quiz-reset starts over
make test-quiz               # unit tests for tools/quiz.py, and validates every quiz bank
make test-lib                # kubeconfig helper tests (needs kubectl, no cluster)
make test-shell              # envs/shell helpers/vimrc/install
make test-examples           # every jq/yq example in Chapter 03 against pinned jq/yq
make epub                    # the book as dist/kubestronaut-book.epub (pandoc + mermaid-cli, pinned in versions.env)
LAB_DEBUG=1 make verify CH=4 # shell trace for failing checks
```

Running one thing at a time:

```bash
LAB_ONLY_TASK=3 make verify CH=4   # run only check 3 (no match exits 2)
make check CH=4                    # step-by-step labs: the current task only
make test CH=3 PART=b1             # one part of a multi-part lab
make mock-test EXAM=part1          # one mock exam
python3 tools/test_render_questions.py   # one renderer test file (make test-render runs it)
bash tools/test-lib.sh             # kubeconfig helpers (needs kubectl, no cluster)
bash tools/test-shell.sh           # envs/shell (needs no cluster)
```

Tier 2 labs (Chapters 18, 19, 20, 27, 30, 32, 33, 35) and the `part3`, `cka`, `cka2`, and `cks` mocks run on the VMs, never in CI and never in `test-tier1`/`test-mocks`. Test one by hand: `make cluster-pause` in WSL (frees RAM), restore the lab's `LAB_SNAPSHOT` from the host, then run the loop on `cp1`. `test-lab.sh` checks the snapshot and skips the reset phase, so restore again before every run.

```powershell
.\envs\vagrant\kbook-vm.ps1 restore cluster-prev                          # host; the lab's LAB_SNAPSHOT
cd envs\vagrant; vagrant ssh cp1 -c "cd /kbook && make test CH=19"        # or: make mock-test EXAM=part3
```

No cluster needed: `make lint`, `make questions-check`, `make test-render`, `make test-quiz`, `make test-harness`, `make test-shell`, `make test-lib`, `make test-examples`. Local tools for these: bash, make, shellcheck, yamllint, `markdownlint-cli2` at the version pinned in `versions.env`, pinned `jq` and `yq`, Python 3 with `tools/requirements.txt` (PyYAML), and vim. Labs and `make test*` on a cluster also need docker, kind, and kubectl; Chapters 14, 67, 68, 69, and 71, the `part9`, `part10`, and `ckne` mocks, and the `cilium` profile need Helm, Chapter 34 Trivy and cosign, Chapter 36 Part mesh, Chapters 61, 63, 66, and 68 to 71, and the `part8` to `part10` mocks istioctl, and Chapter 62 the `cilium` CLI, and the Calico steps of Chapter 65's walkthrough `calicoctl` (at `CALICO_VERSION`), at the versions in `versions.env` (CI installs them). Part V needs only docker. A second kind cluster, or rebuilding one often, may need `fs.inotify.max_user_instances=512` (`cluster.sh` prints the fix).

CI (`.github/workflows/labs.yml`) installs the same pinned tools, runs lint, questions-check, test-render, test-quiz, test-harness, test-shell, test-examples, then, in the `tier1-labs` job, builds the `calico` profile with `make cluster` and runs test-lib, `test-tier1 PROFILES=calico`, and `test-mocks PROFILES=calico`; a parallel `network-labs` job builds the netlab and runs test-tier0, then `test-tier1` and `test-mocks` with `PROFILES="nocni cilium cilium-kpr"` (a new profile must be added there). It also runs weekly to catch upstream drift. A second workflow (`.github/workflows/epub.yml`) builds the EPUB on every push to `main` and publishes it as a GitHub release tagged `book-<date>-<commit>`. `tools/build-epub.sh` takes the README, every chapter (01–74), the networking glossary, and the mock exams' question pages (never their solutions); `tools/epub/filter.lua` renders Mermaid blocks to PNG and turns links to repo files into plain text.

## Architecture

- **`versions.env`** is the single source of truth for the Kubernetes version, kind node image, cluster name, and tool pins. The Makefile `include`s and exports it; CI reads it too. Never hard-code versions elsewhere.
- **Cluster profiles.** The kind cluster is built from `envs/kind/profiles/<name>/` (`cluster.yaml` + optional `install.sh`) by `tools/cluster.sh up|fresh <profile>`, which reuses a cluster on that profile and rebuilds it otherwise; the marker records `profile` (no key = `calico`). `calico` (Calico + metrics-server) is the default and the only profile Parts I to IV and the existing mocks use; `nocni` and `cilium` serve Parts VI and VII (and Chapters 64 and 65 use `cilium`), and `cilium-kpr` (Cilium without kube-proxy, with LB-IPAM and L2 announcements, the egress gateway, Gateway API, and the BGP control plane; Chapter 59's lab adds an FRR router container) the chapters after them; Chapters 61 and 63 stay on `calico` and their labs install and remove Istio themselves (63 with the Gateway API Inference Extension switched on), as do Chapter 66 (which also turns Cilium's WireGuard on and off with Helm, and builds a new cluster when IPsec has left xfrm policies on the nodes) and the `part8` mock on `cilium-kpr`, and Chapter 67 (`cilium-kpr`) installs and removes cert-manager with Helm, reusing a Helm release `cert-manager` that is already there, and Chapter 68 (`cilium-kpr`) installs and removes Istio and turns Cilium's mutual authentication (with SPIRE) on and off with Helm, and the `part9` mock (`cilium-kpr`) installs Istio and cert-manager when they are missing (removing only what it installed) and turns Cilium's encryption off at setup and teardown, and Chapter 69 (`cilium-kpr`) installs Prometheus with Helm and Istio when it is missing, and turns Hubble's metrics on and off with Helm, and Chapter 70 (`cilium-kpr`) installs and removes Istio with a tracing provider (its setup refuses an Istio without one), and Chapter 71 (`cilium-kpr`) installs and removes Istio with JSON access logs, switches Hubble's flow export on and off with Helm, and puts CoreDNS's Corefile back (`lab/.state/Corefile.orig`), as does the `part10` mock (`cilium-kpr`), whose Istio also has a tracing provider and which installs Prometheus as the Helm release `p10`, and the `ckne` mock (`cilium-kpr`, no mesh) turns Hubble's HTTP and drop metrics on with Helm at setup, puts Cilium's MTU, encryption, and metrics back at setup and teardown (`MTU=0`: `MTU=null` does not undo it), starts seven `ckne-` containers on the kind network (an FRR router among them), and puts the Corefile back; `multi` (Chapter 62) is two clusters, `kbook` and `kbook2` (`CLUSTER2_NAME`), each with Cilium and the ClusterMesh API server, which `cluster.sh` builds, pauses, and deletes together; its labs pass `--context` to every call and use `LAB_EXTRA_CONTEXTS`, `LAB_EXTRA_CLUSTERS`, `require_cluster2`, and `LAB_SNAPSHOT_CONTEXTS` (the read-only snapshot in the second cluster) (`istio` is planned). A lab names its profile with `LAB_PROFILE`; CKNE setups call `cluster_require`/`cluster_fresh` (`LAB_RESETS_CLUSTER=1` for labs that change the nodes). `require_lab_cluster` refuses a cluster on the wrong profile.
- **Tier 0 (`envs/netlab`, Part V)** is one privileged container (`kbook-netlab`, `--network none`) built from `envs/netlab/Dockerfile` (bump `NETLAB_IMAGE` when it changes); `/opt/netlab` is mounted read-only from `envs/netlab/rootfs` (`topo.sh` with host/switch/router/wire/addr/route/daemon/web/answers, and the reader's helpers `on`, `netmap`, `topo`, `labhttp`). Lab scripts run on the host and reach in with `nl`, `nl_ns`, `nl_script`, `nl_file`, and predicates like `can_ping`, `http_says`, `answer_is`. Every Tier 0 setup starts with `netlab_fresh`, so `reset.sh` is `exec setup.sh`, and `run-lab.sh` handles teardown by removing the container. Random per-setup values live in `lab/.state/`.
- **`tools/run-lab.sh`** is the dispatcher behind every chapter and mock target: it resolves the lab dir (`lab-path.sh`: a number means `chapters/NN-*`, a name means `mock-exams/<name>`), validates `PART` against `LAB_PARTS` (bad/unexpected part = exit 2), exports `LAB_PART`, and execs `<lab dir>/lab/<action>.sh`. `use-namespace` is generic (`tools/use-namespace.sh`), not per-lab.
- **`tools/lib.sh`** is sourced by every lab script and provides `require_lab_cluster`, `lab_create_ns`/`lab_teardown_ns`, `wait_for`, `check`/`check_optional`/`finish_checks` (with `LAB_ONLY_TASK=<id>`, only that check runs; no match exits 2), `check_weighted <id> <weight> ...` for exam-style labs (weights must sum to 100; `KBOOK_PASS_PERCENT` sets a mock's pass mark; never mixed with `check`), `report_elapsed`, `lab_course_reset`/`lab_course_remove` (answer folders, refused outside `/tmp/kbook/<name>`), and `lab_save_kubectx`/`lab_restore_kubectx`/`lab_delete_contexts`. `require_lab_cluster` refuses to run unless the context is exactly `kind-${CLUSTER_NAME}` (or `LAB_CONTEXT`/`LAB_EXTRA_CONTEXTS`) **and** the cluster has `kube-system/kbook-lab-marker` (on the right profile, for Tier 1). It also has the Tier 0 helpers above and the Tier 1 networking helpers (`kind_preload`, `node_exec`, `probe_pod`, `pod_can_reach`, `pod_http_says`, `pod_resolves`).
- **`tools/test-lab.sh`** proves, per part: verify fails on the untouched lab and after reset (non-vacuous checks), setup is idempotent, verify is read-only (normalized namespace snapshot via `snapshot-state.sh`/`snapshot-normalize.py` must match before/after), every task fails on its own (`LAB_ONLY_TASK`) on the untouched lab and after reset, verify passes after solve, text tasks and checks match one to one, step-by-step labs pass `make check` for every task in order, and sentinel namespace/ConfigMap/ClusterRole survive with the same UIDs (skipped for Tier 0 and `LAB_RESETS_CLUSTER=1` labs). Tier 1 labs run on their profile (switched first, so order does not matter); `LAB_SNAPSHOT_CLUSTER` and `LAB_SNAPSHOT_NODES=1` widen the read-only snapshot; Tier 0 labs snapshot the netlab's configured state instead. On Tier 1 it ends each part with the lab's teardown, so cluster-scoped changes (Chapter 17's node taint) do not leak into the next lab; a teardown must undo everything outside the lab's namespaces. Run `make test-harness` whenever `tools/` changes.
- **`tools/step.sh`** is the KodeKloud-style runner. It reads tasks from the chapter text itself: `### Task <id>: ...` headings in `## Hands-on lab` (or `#### Task` under `### Part <part>: ...` for multi-part labs). The Nth heading is `check N` in `verify.sh`; heading ids like `A1` are labels only. Progress lives in `lab/.state/step[-<part>]`. If the headings are `Question N | ...` instead, the lab is exam style: `make lab` prints a banner and `make check` refuses. Mock exams (`mock-exams/<name>/<name>.md`, `## Question` headings) are always exam style.
- **Tier 2 (`envs/vagrant`)** is three VirtualBox VMs (`cp1`, `node1`, `node2`) built with kubeadm by a host driver (`kbook-vm.ps1` on Windows, `kbook-vm.sh` elsewhere: `build`, `restore <snapshot>`, `ssh`). Snapshots: `prereqs` (tools, no cluster), `cluster` (K8S_VERSION), `cluster-prev` (K8S_PREV_VERSION). Readers and Tier 2 labs run on `cp1` from `/kbook` with context `kbook-vm`; `require_snapshot` checks `/etc/kbook/snapshot`, and `make reset` on a Tier 2 lab only prints the host restore command. Chapter 18 Part ha adds `cp2`, `cp3`, and an HAProxy `lb`, defined only with `KBOOK_HA=1` (`build-ha` once, then `restore-ha` to snapshot `ha-prereqs`; node1 and node2 halted). A lab part can name its own snapshot with `LAB_SNAPSHOT_<part>`; `test-lab.sh` then tests one part at a time. CI cannot run it: verify with `make test-tier2-env` on `cp1`. `make cluster-pause`/`cluster-resume` free the RAM the kind cluster holds.
- **Questions** live in each chapter's `questions.yaml` (types `mcq` and `task`, exam tags limited to KCNA/KCSA/CKAD/CKA/CKS/CKNE; Part V foundations questions are untagged). `tools/render-questions.py` renders them between `<!-- QUESTIONS:START -->` / `<!-- QUESTIONS:END -->` in the chapter file. Edit the YAML, then `make questions`; never hand-edit the rendered block. `make questions-check` fails when a chapter file is stale.
- **Step runner and checks stay in one-to-one order.** `tools/step.sh` builds its task list from the `### Task N` headings in the chapter text, and `check N` in `verify.sh` must be the same task. Adding, removing, or reordering a task means changing both.
- **Snapshots ignore CNI noise.** The read-only check compares a normalized namespace snapshot (`snapshot-state.sh`, `snapshot-normalize.py`). The normalizer drops the Calico `cni.projectcalico.org/` annotations and Multus `k8s.v1.cni.cncf.io/network-status`, so a CNI change does not look like a lab change.
- **Harness sandbox.** `tools/test-harness.sh` copies the repo into a sandbox and runs the lab framework against `tools/testdata/fake-kubectl.py`, so the loop's guarantees are tested without a cluster. Its copy must not carry a reader's `lab/.state/` (it is deleted from the copy).

### Chapter layout

`chapters/NN-slug/NN-slug.md` (never `README.md`), `questions.yaml`, optional `manifests/`, and `lab/` with `lab.env`, `setup.sh`, `reset.sh`, `verify.sh`, `solve.sh`, optional `teardown.sh`, `solutions.md`. Copy `chapters/04-pods/` as the single-part template; `chapters/03-kubectl-fluency/` is the multi-part reference (thin dispatchers → `lab/common.sh` → `lab/parts/<part>.sh` defining `part_setup`/`part_verify`/`part_solve`/`part_teardown`). Concept-only chapters (e.g. 01) have no `lab/` and are skipped by `test-tier1`. Tier 2 labs (`LAB_TIER=2`, `LAB_SNAPSHOT`, `LAB_CONTEXT=kbook-vm`, `LAB_CLUSTER_NAME=kbook-vm` in `lab.env`) have no `reset.sh`; their `setup.sh` calls `require_snapshot` and refuses a cluster that has already been changed, and helpers they share live in `lab/common.sh` (Chapter 20 and 27 are the references; Chapter 18 starts from `prereqs`, with no cluster at all).

A Tier 0 chapter (Part V) has `lab.env` with `LAB_TIER=0` and `LAB_ANSWERS=/root/answers/NN` (inside the container), no `teardown.sh`, and `reset.sh` = `exec setup.sh`; Chapter 38 is the reference. A CKNE Tier 1 chapter adds `LAB_PROFILE` and answers in `/tmp/kbook/chNN`; Chapter 53 is the reference (`cilium`), Chapter 48 for `nocni`/`LAB_RESETS_CLUSTER=1`. Part V labs keep the address ranges of the CKNE course's numbering: Chapter N uses `10.0.(N-36).0/24`. Captured output for Part V comes from scratch scripts piped into `docker exec -i kbook-netlab bash`.

Captured command output for Tier 2 chapters comes from scratch scripts in `envs/vagrant/.state/` (git-ignored, mounted on `cp1` at `/kbook/envs/vagrant/.state/`), run with `vagrant ssh cp1 -c "bash /kbook/envs/vagrant/.state/<script>.sh"`. From PowerShell, put multi-command or quoted work in such a script rather than inline: PowerShell 5.1 rejects `&&` and mangles nested quotes.

A mock exam (`mock-exams/<name>/`) has the same layout, with the questions in `<name>.md`. Its `lab.env` adds `EXAM_MINUTES` and `EXAM_PASS_PERCENT`, lists all its Namespaces in `LAB_SNAPSHOT_NS`, and lists its own contexts in `LAB_EXTRA_CONTEXTS`; `mock-exams/part1` is the reference. A multiple-choice practice exam (`mock-exams/kcna`) has no `lab/`: just `questions.yaml` (mcq only, ids `<name>-<domain>-NN`), `quiz.yaml` (time, pass mark, questions per domain, checked by `make test-quiz`), and `<name>.md`, whose question block `make questions` renders. `make quiz EXAM=<name>` runs it, saving the attempt under `/tmp/kbook/<name>/`. `mock-exams/part3` runs on the Tier 2 VMs (snapshot `cluster-prev`) and is tested by hand on `cp1`. After `solve.sh`, the test loop requires every question to pass (`KBOOK_REQUIRE_ALL=1`), not only the pass mark.

### Lab rules that are easy to break

- Each lab owns `LAB_NS` (per-part namespaces include the part name); never put state in `default`/`kube-system`. Always pass `-n`; `lab_create_ns` never changes the kubeconfig.
- Local state goes in `lab/.state/` (git-ignored) but **never wipe the whole directory**: it holds `.state/kubectx`. Reader answer files go to fixed paths like `/tmp/chNN-*.txt`, removed by setup and teardown.
- No `sleep`; use `wait_for`. Pin image tags (no `latest`).
- Checks test outcomes, not commands, must not depend on task order, and must enforce every constraint the task text states (and no more).
- With `pipefail`, never end a pipeline in `grep -q`: capture output first, then `grep -q ... <<<"$out"`.
- Contexts a lab creates must start with the chapter prefix (`ch03-`); so do Docker containers it starts on the kind network (`ch53-outside`).
- Networking checks must not hang: `ping -c1 -W2`, `curl --max-time 3`, `dig +time=2 +tries=1`. Scripted captures need `tcpdump --immediate-mode`. In scripts piped into the netlab, give `nc`, `curl`, and `dig` `</dev/null`. An iptables DNAT rule with `--to-destination ip:port` needs `-p tcp`.

## Writing conventions

The full rules are in `docs/style-guide.md` and `docs/chapter-template.md`; read them before writing a chapter. The ones easiest to break:

- Commands in `bash` fences with no prompts; output in separate `text`/`yaml` fences. Commands must have been run on the pinned version.
- Exam callouts use exactly `> **Exam tip:** ...` and must never imply real exam content. Questions are original, 10–15 per chapter, and every answer is explained.
- Labs are 3–6 tasks as `### Task N: Title`. Each task states the goal and a spec list of exactly what the check enforces. Lab-wide notes go above the first task. Exam-style labs use `Question N | Title`, a plain `Task weight: N%` line (no emphasis, for MD036), and a `Use context:` line.
- Markdownlint allows only `<details>`, `<summary>`, and `<br>` HTML; line length is not enforced. In `questions.yaml`, wrap anything with `<...>`, URLs, or bare host names in backticks.
- Parts V to X: every networking term is bold where defined and added to `appendices/glossary.md` (never used before its chapter); every Concepts section has a Mermaid `sequenceDiagram` packet walk followed by `*Text description:*`; the extra callout is exactly `> **Why this matters for Kubernetes:** ...`; headers say `> **Exams:** CKNE · <domain and competencies>`.
