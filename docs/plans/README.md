# Feature plans

Each feature gets a plan here before it is built. A plan records the design decisions, the order of
work, the tests and the documentation changes, so the reasoning stays with the code after the branch
is merged.

| Plan | Feature | Branch | Status |
| --- | --- | --- | --- |
| [f10-deploy.md](f10-deploy.md) | F10: agent index switch, index clean-up, agent API deployment | `feature/f10-deploy` | In progress |

## Conventions

- File name: the stage or feature identifier, then a short name, in kebab case (`f10-deploy.md`).
- Status: *Proposed* (written, awaiting agreement), *Approved* (agreed; implementation may start),
  *In progress*, *Done* (merged), *Superseded* (link to the replacement).
- A plan is updated when a decision changes during implementation. The decision log in
  [task-definition.md](../task-definition.md#3-decision-log) records the decisions that outlive the feature.
- Plans describe intended work. The architecture and task definition describe what is implemented.
