# Mock exams

Timed, scored exam simulators, one at the end of each Part and one or two per
certification.

## Multiple-choice practice exams

The KCNA and KCSA have no lab; their practice exams run in the terminal
(`tools/quiz.py`), timed and scored like the real ones, with the questions in a
new order each attempt. The Part V quiz works the same way.

| Exam | Covers | Questions | Time | Pass mark |
| --- | --- | --- | --- | --- |
| [`kcna`](kcna/kcna.md) | The four KCNA domains, weighted as in the curriculum | 60 | 90 min | 75% |
| [`kcna2`](kcna2/kcna2.md) | Set 2: 60 more questions, none repeated from `kcna` | 60 | 90 min | 75% |
| [`kcsa`](kcsa/kcsa.md) | The six KCSA domains, weighted as in the curriculum | 60 | 90 min | 75% |
| [`part5`](part5/part5.md) | Part V (Chapters 38 to 47), networking from zero, before the CKNE Parts | 40 | 60 min | 75% |

```bash
make quiz EXAM=kcna          # start or resume; answer with a letter, flag, review, submit
make quiz-reset EXAM=kcna    # throw the attempt away
```

## Performance-based mock exams

In the style of killer.sh. Each one builds its own Namespaces and kubectl
contexts on your lab cluster, gives you a fixed time and a pass mark, and
scores the weighted questions all at once. A question counts when everything
it asks for is right.

| Exam | Covers | Questions | Time | Pass mark |
| --- | --- | --- | --- | --- |
| [`part1`](part1/part1.md) | Part I (Chapters 02 to 06), CKAD/CKA style | 18 | 120 min | 66% |
| [`part2`](part2/part2.md) | Part II (Chapters 07 to 16), CKAD/CKA style | 14 | 120 min | 66% |
| [`part3`](part3/part3.md) | Part III (Chapters 17 to 28), CKA style, on the Tier 2 VMs | 16 | 120 min | 66% |
| [`ckad`](ckad/ckad.md) | The full CKAD: every domain, weighted as in the curriculum | 20 | 120 min | 66% |
| [`ckad2`](ckad2/ckad2.md) | CKAD set 2: 20 more questions, none repeated from `ckad` | 20 | 120 min | 66% |
| [`cka`](cka/cka.md) | The full CKA: every domain, weighted as in the curriculum, on the Tier 2 VMs | 18 | 120 min | 66% |
| [`cka2`](cka2/cka2.md) | CKA set 2: 18 more questions, none repeated from `cka`, on the Tier 2 VMs | 18 | 120 min | 66% |
| [`cks`](cks/cks.md) | The full CKS: every domain, weighted as in the curriculum, on the Tier 2 VMs | 15 | 120 min | 67% |
| [`part6`](part6/part6.md) | Part VI (Chapters 48 to 52), CKNE Core Infrastructure and CNI; builds its own cluster | 8 | 60 min | 67% |
| [`part7`](part7/part7.md) | Part VII (Chapters 53 to 58), CKNE Service Networking and DNS, on the `cilium-kpr` profile | 8 | 60 min | 67% |
| [`part8`](part8/part8.md) | Part VIII (Chapters 59 to 63, without 62), CKNE Advanced Traffic Management, on the `cilium-kpr` profile with Istio | 8 | 60 min | 67% |
| [`part9`](part9/part9.md) | Part IX (Chapters 64 to 68), CKNE Network Security and Policy, on the `cilium-kpr` profile with Istio and cert-manager | 8 | 60 min | 67% |
| [`part10`](part10/part10.md) | Part X (Chapters 69 to 71), CKNE Observability, on the `cilium-kpr` profile with Istio, Prometheus, and Jaeger | 8 | 60 min | 67% |
| [`ckne`](ckne/ckne.md) | The full CKNE: every domain, weighted as in the curriculum, all of it with Cilium, on the `cilium-kpr` profile | 17 | 120 min | 67% |
| [`ckne2`](ckne2/ckne2.md) | CKNE set 2: 17 more questions, none repeated from `ckne`, on the two connected clusters of the `multi` profile, with Istio and Multus | 17 | 120 min | 67% |

```bash
make cluster                       # once
make mock EXAM=part1               # build the exam; the clock starts when it is ready
make mock-score EXAM=part1         # score, as often as you like
make mock-reset EXAM=part1         # start over
make mock-solve EXAM=part1         # reference solution (spoilers!)
make mock-teardown EXAM=part1      # remove it and restore your kubectl settings
```

`part3`, `cka`, `cka2`, and `cks` run on `cp1` of the Tier 2 VMs instead of the kind cluster,
from the `cluster-prev` and `cluster` snapshots; their question files explain the
setup. To start one over cleanly, restore its snapshot on the host.

Each exam's questions are in `<name>/<name>.md` and its worked solutions in
`<name>/lab/solutions.md`. Read the solutions only after you have scored.
