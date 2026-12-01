# 0014. Command-line client

- Status: Accepted
- Date: 2026-12-01

## Context

The graphical apps (0002, 0013) come after the sync core: stage 1 has no UI at all, and the first graphical app arrives in stage 2. Without another consumer, each stage of the core could only be tried through tests, and its public interface would be shaped by nobody but its authors. A command-line client can use the core from the first stage on, and is useful in its own right for people who live in a terminal and for scripts.

## Decision

- The command-line client is a first-class application of the project, not a throwaway test tool.
- It runs on macOS and is built on the same shared core as the graphical apps (0004); it holds no mail logic of its own.
- It grows with every stage: in stage 1 it adds accounts, syncs, and lists mailboxes and messages; reading, sending, search and groups follow as the core gains them.
- Its output is usable in scripts: it has a machine-readable output mode.
- The same constraints apply as everywhere: it is free (0003) and talks to no project server (0001).

## Consequences

- Every core capability gets a second consumer early, which keeps the core's public interface honest.
- Each stage can be tried on real mailboxes before any graphical UI exists.
- It is extra surface to document, test and maintain.
- Open: its name, and how it is distributed.

## Revisit when

The owner chooses to.
