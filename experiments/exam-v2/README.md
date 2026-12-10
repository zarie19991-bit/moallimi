# Exam engine v2 — isolated experiment

This branch is not deployed. No production tables or historical grades are changed.

## Current implementation
- The player maintains separate server-acknowledged and local answer objects.
- For allow-back exams, background saves send changed answers; final delivery retains full answers. Forward-only exams retain the original request path.
- The snapshot codec reconstructs the complete JSON question and exact option order/correct index using a shared dictionary.
- The dictionary contains answer keys and must remain server-side, with no public client access.

## Verification
`node experiments/exam-v2/regression.mjs`
Synthetic checks: 500 snapshots × 60 questions, option permutation round trips, duplicate/mixed option values, answer deltas.
Read-only production SQL measurement of the 8 December exam: 104 attempts, 6240 question instances, 60 canonical shared questions, zero reconstructed JSON mismatches, estimated logical question JSON reduction 96.9%. This is not measured physical disk reduction or a network load test.

## Required before deployment
1. Export a full encrypted backup to a private destination, verify a restore in an isolated database (including roles, migrations and storage objects).
2. Add private snapshot tables and an immutable version manifest; preserve legacy snapshots until full equivalence is proven. Migrate in bounded batches, compare row counts, option ordering, exact reconstructed JSON, and original grades.
3. Adapt every reader (grading, OMR, analytics, training triggers, recovery) and verify permissions and rollback paths. Do not delete existing snapshot columns before passing these gates.
4. Move OMR image files to a private bucket with authenticated access; verify byte hashes and availability before removing original image values. Archive only verified nonoperational records. Compact tables during approved maintenance after backup.
5. Move expensive derived reporting off the critical submission path using durable, idempotent jobs; validate eventual results and job retry behavior.
6. Run real end-to-end tests on an isolated host with synthetic users at 50, 100, 200, 300, 500 and 1000 simultaneous sessions. Measure p95 start/save/submit latency, error rate, recovered answers, isolation, receipt consistency, and queue throughput. Include disconnections and reloads; do not stress production or use real pupil identities.
7. Switch gradually only after acceptance; retain the previous release and rollback path.

No new paid service is authorized by this experiment.

## Disk incident — 2026-12-10
Production reports 746 MB and the organization is on Free (500 MB database quota). A read-only whole-history distinct/reconstruction query hit PostgreSQL 53100 (temporary-file disk space exhaustion). The project still answers lightweight queries. Stop heavy queries, backfills, additional production DDL and table rewrites until disk headroom and a verified private backup are available. Do not interpret this incident as proof that all client network errors share the same cause.

`worksheet-queue.sql` stages a coalescing, retryable owner-only worksheet queue. It replaces only the worksheet trigger in an isolated restored database, leaving grading and other evidence triggers in place. No worker schedule is installed and SQL has not been executed. Verify output equivalence, failure retries, concurrent updates and queue drain before deployment. The old snapshot project is paused and there is no active development database branch. No paid resources were created.
