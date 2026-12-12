# Feature plans

Each feature gets a plan here before it is built. A plan records the design decisions, the order of
work, the tests and the documentation changes, so the reasoning stays with the code after the branch
is merged.

| Plan | Feature | Branch |
| --- | --- | --- |
| [f10-deploy.md](f10-deploy.md) | F10: agent index switch, index clean-up, agent API deployment | `feature/f10-deploy` |
| [f9-resource-checks.md](f9-resource-checks.md) | F9 checks for Azure AI Search, Azure OpenAI and agent configuration | `feature/f9-resource-checks` |
| [bicep-infra.md](bicep-infra.md) | Bicep templates for the SOC resource group | `feature/bicep-infra` |
| [chat-panel.md](chat-panel.md) | Chat panel on the playbook site | `feature/chat-panel` |

Suggested order: F9 resource checks, then Bicep (its tests map each setting to an F9 check), then the chat
panel (it needs settings from the Bicep templates and starts with a spike in a deployed environment).

## Conventions

- File name: the stage or feature identifier, then a short name, in kebab case (`f10-deploy.md`).
- Status, in the header of each plan (not in this index, so parallel branches do not conflict here):
  *Proposed* (written, awaiting agreement), *Approved* (agreed; implementation may start), *In progress*,
  *Done* (merged), *Superseded* (link to the replacement).
- A plan is updated when a decision changes during implementation. The decision log in
  [task-definition.md](../task-definition.md#3-decision-log) records the decisions that outlive the feature.
- Plans describe intended work. The architecture and task definition describe what is implemented.
