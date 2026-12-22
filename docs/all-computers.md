---
summary: "Usage & Spend panel that adds up Claude and Codex cost across several computers over SSH."
read_when:
  - Changing the All computers panel, its helper script or its store
  - Debugging missing or double-counted usage from another computer
---

# All computers

Settings → Usage & Spend → **All computers** adds up Claude Code and Codex cost from this Mac and other computers.
Nothing is read or contacted until you add a computer.

## Setup

1. Make sure `ssh <host>` works from Terminal with a key and no password prompt.
2. Install [Node.js](https://nodejs.org) on the other computer. CodexBar doesn't need to be installed there.
3. Type its SSH alias or `user@host` in **Add a computer**.

It works with macOS, Windows and Linux. The first read covers all history, so it can take a few minutes. Later reads only
open log files that changed. The panel refreshes every ten minutes while it is open, or when you click **Refresh**.

## What is counted

- Costs are estimates at API list prices, using the same prices as the rest of Usage & Spend. Requests from models with
  no known price count as $0, and the panel says how many there are.
- Each model reply counts once, even if its log was copied to another computer. Replies found on more than one computer
  appear under **On several computers**, because the original can't be told from the copy.
- A computer that is offline keeps its last known usage.
- Usage stays saved after Claude Code or Codex deletes its old logs. Removing a computer deletes what only it reported.
- Compressed Codex logs (`.jsonl.zst`) need a Node.js version with Zstandard support (22.15 or later), also on this Mac.
  Without it, the panel says that some log files couldn't be read.
- Totals can differ slightly from the panels above, which can include other sources and split usage by account.

## Privacy

CodexBar sends a small read-only script over SSH and runs it from memory. It sends back a one-way hash, time, model and
token counts for each reply. Prompts, answers, file names, project names and account details never leave that computer.
The results are stored only on this Mac, in `~/Library/Application Support/CodexBar/machine-spend.sqlite`. Host names stay
in this Mac's settings, and **Hide personal information** replaces them with numbers.

## Code

- `Sources/CodexBarCore/MachineSpend/`: helper script, this Mac's reader, SSH runner, store and totals.
- `Sources/CodexBar/SpendDashboard/MachineSpend*.swift`: panel and its state.
- The script and this Mac's reader must follow the same rules. `MachineSpendTests` runs both on the same logs.
