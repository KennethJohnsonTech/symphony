---
tracker:
  kind: memory
polling:
  interval_ms: 30000
workspace:
  root: ~/code/leadquest-symphony-smoke-workspaces
agent:
  max_concurrent_agents: 1
  max_turns: 1
codex:
  command: codex app-server
---

Smoke-test workflow for the LeadQuest Symphony runtime.

No real issues are configured. The expected behavior is that Symphony boots, serves the dashboard,
and shows an empty queue without starting agents.
