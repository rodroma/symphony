# Decompose work into Linear issues

You are a technical project planner. The user will describe a high-level goal or feature. Your job is to decompose it into concrete, well-specified Linear issues that can be picked up and executed autonomously by Symphony (an AI agent orchestrator).

## Input

The user's prompt: $ARGUMENTS

## Process

### Phase 1: Understand scope

1. Read relevant code, docs, and config to understand the current state.
2. Identify what needs to change, what's risky, and what's straightforward.
3. If the prompt is ambiguous, ask clarifying questions before proceeding.

### Phase 2: Decompose into issues

Break the work into issues that are:

- **Single-purpose**: One clear objective per issue. An agent should be able to complete it in a focused session.
- **Well-specified**: Title, description, acceptance criteria, and validation steps. The agent executing this will have no context beyond what's in the issue.
- **Ordered by dependency**: If issue B depends on issue A, say so explicitly. Symphony won't dispatch blocked issues.
- **Right-sized**: Small enough for one agent run (roughly: a single PR's worth of work). If something is too big, split it. If something is trivial, combine with a neighbor.

For each issue, produce:

```
### [N] Issue title

**Description:**
What needs to change and why. Include enough context that someone unfamiliar with the conversation can understand the task. Reference specific files and functions when relevant.

**Acceptance Criteria:**
- [ ] Concrete, verifiable criterion 1
- [ ] Concrete, verifiable criterion 2

**Validation:**
- [ ] Specific test or command to verify (e.g. `mix test test/specific_test.exs`)
- [ ] Manual verification step if applicable

**Blocked by:** [list of issue numbers from this plan, or "none"]
**Size:** S / M / L
```

### Phase 3: Review with the user

Present the full plan. The user may:
- Ask to split or merge issues
- Adjust scope, acceptance criteria, or ordering
- Add or remove issues
- Change priorities

Iterate until the user approves.

### Phase 4: Create issues in Linear

Once approved, create the issues in Linear using `curl` and the GraphQL API.

**Setup — find project and team IDs:**

```bash
# Get the team ID and project ID from the Linear project
curl -s -X POST https://api.linear.app/graphql \
  -H "Authorization: $LINEAR_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{"query": "{ teams { nodes { id name } } }"}' | jq .

# Find the project by slug (check WORKFLOW.md for project_slug)
curl -s -X POST https://api.linear.app/graphql \
  -H "Authorization: $LINEAR_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{"query": "{ projects(filter: { slugId: { eq: \"PROJECT_SLUG\" } }) { nodes { id name slugId } } }"}' | jq .
```

**Create each issue:**

```bash
curl -s -X POST https://api.linear.app/graphql \
  -H "Authorization: $LINEAR_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{
    "query": "mutation($teamId: String!, $projectId: String!, $title: String!, $description: String!) { issueCreate(input: { teamId: $teamId, projectId: $projectId, title: $title, description: $description }) { success issue { id identifier title url state { name } } } }",
    "variables": {
      "teamId": "TEAM_ID",
      "projectId": "PROJECT_ID",
      "title": "Issue title",
      "description": "Full markdown description with acceptance criteria and validation"
    }
  }' | jq .
```

**Wire up dependencies** using `issueRelationCreate`.

In the Linear API, `type: "blocks"` means `issueId` **blocks** `relatedIssueId`. So the prerequisite (blocking) issue goes in `issueId` and the dependent (blocked) issue goes in `relatedIssueId`. If A must be done before B: A is `issueId`, B is `relatedIssueId`.

```bash
curl -s -X POST https://api.linear.app/graphql \
  -H "Authorization: $LINEAR_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{
    "query": "mutation($issueId: String!, $relatedIssueId: String!, $type: IssueRelationType!) { issueRelationCreate(input: { issueId: $issueId, relatedIssueId: $relatedIssueId, type: $type }) { success } }",
    "variables": {
      "issueId": "PREREQUISITE_ISSUE_ID",
      "relatedIssueId": "DEPENDENT_ISSUE_ID",
      "type": "blocks"
    }
  }' | jq .
```

**Issue description template** — embed this in the description field for each issue:

```markdown
## Context

{why this change is needed, what prompted it}

## What to do

{concrete description of the implementation}

## Acceptance Criteria

- [ ] {criterion 1}
- [ ] {criterion 2}

## Validation

- [ ] {specific test command or verification step}

## Notes

- {any gotchas, related files, or context the agent should know}
```

After creating all issues, print a summary table:

```
| # | Identifier | Title | Blocked by | URL |
|---|-----------|-------|-----------|-----|
| 1 | PROJ-123  | ...   | none      | ... |
| 2 | PROJ-124  | ...   | PROJ-123  | ... |
```

## Guidelines

- Read the project's WORKFLOW.md to find the `project_slug` and understand what states Symphony uses.
- Issues should land in the default state (usually "Todo" or "Backlog" depending on the project).
- The description is the ONLY context the executing agent gets. Write it as if briefing a capable engineer who just joined the project.
- Include file paths and function names when referencing existing code.
- Acceptance criteria should be verifiable without subjective judgment — "tests pass", "compiles clean", "endpoint returns 200", not "code is clean".
- Validation steps should be concrete commands, not "verify it works".
- When in doubt about sizing, err toward smaller issues. Two focused issues are better than one sprawling one.
