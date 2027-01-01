# FSearch • Private search for coding agents

**Draft for review · 30 December 2026 · FSearch 0.2.2 · baseline `4bc11ce`**

One local service maintains a live index of the workspaces the owner selects. Several coding agents can search it concurrently, each with its own permissions. The owner can approve a single search result, selected lines or an exact version of a document. A private filename, the fact that a document matched a query, and its contents are all separate disclosures.

**First release decision.** Start with two agents, one shared project and one private documentation folder. Make ordinary code search fast. Require local review for private matches and every full-document transfer. Exclude credentials entirely. Keep the existing personal search installation separate during the pilot.

## 1. What the owner and agents experience

Suppose a code assistant and a reviewer both search for `retryPolicy`. The project contains a public implementation, a private design note and a credentials file.

1. Both agents immediately receive the matching source lines they may see. Neither learns that the private note matched. The credentials file is excluded from indexing.
2. The code assistant explicitly requests a private review for the same query and gives a reason. It receives an opaque receipt. The owner sees the actual matches in a local review window. The reviewer sees nothing about this request.
3. The owner selects lines 42–48 of the design note, removes a customer name and previews exactly what will be sent. The owner leaves the filename hidden.
4. The code assistant collects those seven edited lines once, labelled “Approved excerpt”. It receives no path, neighbouring lines, total match count or access to the rest of the note.
5. If the assistant needs the whole note, it submits a new request against the excerpt reference. The owner can decline, share another excerpt or approve the exact document. Closing the session cancels outstanding requests.

### Proposed defaults

| Material | Index locally | Reveal a matching name | Reveal a content match or snippet | Deliver a full document |
|---|---|---|---|---|
| Enrolled source and tests | Yes | Allow | Allow bounded excerpts | Ask |
| Ordinary project documentation | Yes | Allow | Allow bounded excerpts | Ask |
| Internal notes with visible titles | Yes | Allow on name search | Ask | Ask |
| Private designs and client documents | Owner opt-in | Ask | Ask | Ask |
| Credentials, private keys, secret stores, excluded paths | No | Deny | Deny | Deny |
| Unenrolled folders or unrecognised files | No | Deny | Deny | Deny |

“Ask” means the owner must release the specific output before the agent can see it. Ordinary searches omit these results silently. A separate review request lets an agent seek permission even when it has no filename. The owner may also initiate sharing from the local interface.

A title may be visible in a filename search while remaining hidden in a grep response. Returning a title for a grep query would confirm that the document contains the search term. Matching counts, symbols, highlighted ranges and definitions follow the content rule too.

### Example assignment for the pilot

| Registered client | Automatic access | May request owner review | Always hidden |
|---|---|---|---|
| Code assistant | Source, tests and public project docs | Full text of visible files and selected private design notes | Other projects, client contracts, credentials |
| Reviewer | Source and tests | Full text of visible files and public project docs | Private designs, other projects, client contracts, credentials |

The owner selects these assignments independently. A reviewer asking for the same private note cannot borrow the code assistant’s permission or trigger a prompt for material outside the reviewer’s assignment.

**Trust boundary.** Existing filesystem permissions stay exactly as granted. For example, an agent granted access to the FSearch checkout can still read it directly. FSearch governs only what its agent interface returns. It neither expands nor revokes access through a shell, editor, personal CLI or other tools. An agent may already have independent access to a protected original. Make that limitation visible in the owner console. Released text may be forwarded to a remote model, and revocation cannot retrieve it.

## 2. Requirements

The proposed defaults below apply to the pilot. Current behaviour comes from the baseline source review except where the earlier assessment reproduced a defect.

| ID | Example | Current behaviour | Required outcome |
|---|---|---|---|
| R1 | Two agents search one project | A daemon already shares an index | One indexing owner, independent authenticated sessions and separate grants |
| R2 | An agent requests the disk root or a sibling project | MCP accepts caller-selected paths | Search only the intersection of enrolled roots, assigned workspace and requested scope |
| R3 | An agent searches for a term found only in private notes | Search can return paths and matching text | Normal response is equivalent to no visible match, including pagination and metadata |
| R4 | The owner shares one matching title | No disclosure workflow exists | Grant only the selected title for this request and this agent |
| R5 | The owner shares seven lines or a complete note | MCP reads extra context locally and has no reviewed document tool | Return only the previewed payload, with a separate decision for any expansion |
| R6 | A file changes, an agent reconnects or the owner revokes access | No version-bound approvals | Reject stale grants, concurrent reuse and cross-session redemption |
| R7 | A private path is reached through recent files, Git, a fallback or an alias | Multiple independent paths produce results | Apply the same rules to every route, including direct reads and errors |
| R8 | A key file is created or an allowed file acquires a secret | Index eligibility is based on file and repository heuristics | Exclude known secret locations before indexing and block suspect output before delivery |
| R9 | The owner inspects yesterday’s disclosures | No per-agent approval ledger | Show which session received what class of data and when, without retaining the payload |
| R10 | An edit keeps the same size, a save fails or a follower runs all day | Three failures reproduced in an isolated assessment build | Correct fresh matches, recoverable index updates and bounded queues |
| R11 | Four agents search while a private request awaits review | Shared execution, no review workflow | Ordinary searches continue independently with fair limits and measurable latency |

## 3. Architecture and ownership

| Component | Responsibility | Reuse or build |
|---|---|---|
| Index owner | Crawl enrolled roots, follow changes, maintain name and content indexes | Reuse the Rust engine and add root restrictions before crawling and on every event |
| Access service | Authenticate sessions, resolve scope, evaluate policy and construct permitted output | New Rust layer inside the trusted daemon |
| Agent connection | Expose a small read-only tool set and transport approved responses | Adapt MCP to act as a thin client with no independent file access |
| Owner console | Enrol clients and roots, inspect requests, preview releases, revoke and audit | Native macOS menu-bar app with a local approval window and search palette |
| Approval store | Hold pending requests and one-use grants, record minimal decision history | New local state, with sensitive previews held only in memory |

### Service boundary

- The trusted launcher assigns a client identity, workspace and new session to each connection. Bind it to a private inherited connection or equivalent isolated channel. Treat agent names, working directories, MCP roots and reasons supplied by the client as untrusted input. A shared operating-system account alone cannot identify two agents.
- Use separate owner and agent interfaces. The agent interface exposes no registration, granting, policy editing, unrestricted daemon launch or raw index access. Keep owner credentials out of project files and agent environments.
- Start the private service with an empty, separate data directory. Never import whole-disk snapshots, history or cached results into it. Refuse agent requests if session or policy validation fails. The personal CLI retains its existing permissions.
- Scope indexing, event replay, first-run searches, direct scans and recovery to enrolled roots. Apply exclusions before indexing names or content. Revoke query access immediately on policy changes, then purge affected cached data and rebuild affected index sections.
- The service evaluates visibility before ranking, counting and pagination. Recheck the exact output immediately before delivery. Filter hidden candidates before they consume a page. Keep any result cache specific to session, workspace, policy revision and file version.
- Resolve paths against trusted roots and validate file identity through the opened handle. Reject symlink traversal, ambiguous aliases, unapproved mounts and multiply linked files in the first release. Check identity and version again before release. Never reopen an agent-supplied path to expand context.

### Rule evaluation

A permanent denial always wins. Otherwise combine workspace, agent, path, document classification and requested operation using the most restrictive applicable decision. Missing or invalid policy denies access. Agent roots can narrow scope only. Repository-controlled files may add exclusions and can never expand permission.

Classify new files before making them searchable. Block known sensitive filenames and directories first. Apply local secret checks to eligible text and outgoing previews. Quarantine suspect files pending owner classification. Detection is imperfect, so sensitive projects should default to review even when scanning finds nothing. Treat documents as untrusted data and render previews as inert text.

### Agent tools

| Tool | Intended contract |
|---|---|
| `find_files`, `grep`, `multi_grep` | Return permitted results immediately, with workspace-relative names where authorised. Never include hidden totals or suggest a private match exists. |
| `request_review` | Accept a query or scoped reference, requested disclosure and reason. Return a random receipt for every valid request, independent of private matches. |
| `collect_review` | Return pending, the approved payload once, or a generic closed response. Bind receipts to the requesting session. |
| `read_document` | Request an owner-reviewed text document using a session-bound reference. Return a review receipt under the pilot defaults. |

References convey no authority by themselves. If a title is hidden, an approved excerpt can carry an opaque reference for requesting more. Do not expose raw paths, scores, file sizes, Git metadata or internal timing for hidden resources. Disable recent files, history boosts, raw status, unreviewed file reads and automatic definition expansion on the pilot agent interface.

## 4. Approvals and privacy controls

**What the owner sees.** Show the registered client and session, workspace, local or external destination if known, requested operation, query, agent-supplied reason, document identity, file version and exact outgoing text. Label unknown destinations clearly. Hide sensitive details in system notifications and on the lock screen.

**What the owner can do.** Deny, share selected names, share selected or redacted lines, or share one complete text document. Require explicit selection for each item. Never preselect a full document. Show the final transmitted representation, including labels and metadata. A batch decision covers only the items on the preview.

**Proposed lifecycle.** Requests expire after five minutes. Approved payloads expire after 60 seconds and are consumed atomically before sending. A lost response requires a new request. Agent disconnect, daemon restart, owner lock, revocation, changed file bytes or changed policy invalidates outstanding grants. Check the current file identity and content digest against the reviewed snapshot, then send only the immutable preview. A failed check releases nothing.

**Private matches.** Only the owner sees the candidate list. An empty private review, an out-of-scope query, a denial and an expired request produce the same closed response at the same deadline. Only an actual approval can complete early. A broad query creates one grouped request. Allow three pending reviews per session and coalesce duplicates within that session. Never wait for the user while holding index locks.

**Repeated access.** Cap ordinary snippets at five lines each and 4 KiB per file per response. Track cumulative distinct source ranges by registered agent and file version across queries and reconnects. Require review before releasing the entire file or exceeding 16 KiB of distinct text in 24 hours, whichever comes first. Count context, definitions and alternate spellings together. For short or highly sensitive files, require review from the first match. These limits reduce reconstruction risk. They cannot prevent agents pooling information already released.

**Audit.** Store local timestamp, registered client, session, workspace, opaque document reference, operation, policy revision, decision, release outcome and byte count. Keep decision and delivery separate. Default retention is 30 days with owner deletion. Exclude query text, raw paths, matched lines, preview bodies, credentials and redeemable tokens from logs, diagnostics and telemetry. Keep the audit store and backups outside agent access.

## 5. Delivery plan

Phase 0 is committed. Verification against the locked dependencies remains open. The native Mail preview and the Phase 1 isolation pilot are available for synthetic testing. Later phases are proposed. Run the acceptance tests for each capability before enabling it. Use synthetic files until the isolation checks pass.

### Phase 0 — Establish a reliable baseline · R10

The fixes include nine new regression tests. An isolated Apple Silicon build passed 52 debug tests, 43 release library tests and strict Clippy checks. It used cached dependencies and a temporary mmap implementation because crates.io was unreachable. The [macOS workflow](../.github/workflows/ci.yml) runs formatting, linting and both test suites against the repository checkout with locked dependencies.

| Test | Pass condition |
|---|---|
| Replace `original` with `modified` within one second and keep the length unchanged | Indexed and direct searches agree after change processing |
| Interrupt publication of a replacement segment or fail a batch write | Reopening retains a valid generation. The service reports and retries unfinished work |
| Send 10,000 update batches to a follower | No unread backlog grows with batch count. Taking ownership reconciles current files |
| Supply an invalid index position or a damaged snapshot | Safe rejection or rebuild without an unchecked out-of-range read |

### Priority integration after Phase 0 — Apple Mail

The [native preview](../macos/README.md) searches selected exports in memory. Live mailbox sync and message sharing remain deferred.

**Personal search comes first.** Provide a fast, local, read-only search palette in the native menu-bar app. Begin with an opt-in, owner-only Mail source. Keep message data separate from file search, MCP, agent history and recent files. Agents receive no Mail access by default. Personal search can start before agent permissions are complete.

- Prototype with synthetic messages, then verify the import approach against a mailbox the owner explicitly selects. Prefer a supported read-only source. Avoid depending on undocumented Mail database layouts. Never write to the Mail store or fetch remote content during indexing.
- Combine sender, recipient, subject, quoted phrases, body, account, mailbox, date range and attachment filename. Offer typo-tolerant names, relevance or newest-first ordering, grouped conversations, highlighted matches and opening the original in Mail.
- Start with downloaded messages and attachment metadata. Show coverage, unavailable bodies and last sync. Check moves, deletions, duplicate messages across folders, encoded headers, HTML, quoted replies and indexing after restart. Defer attachment text extraction until a separate parser review.
- For example, a search for `from:alex subject:"renewal" after:2026-09-01 has:attachment` should find relevant messages even when the body never mentions renewal. Test that excluded accounts do not appear in suggestions or totals.
- Only after the agent approval tests pass may the owner opt into sharing Mail results. Review headers, selected text, full messages and individual attachments separately. A message approval never includes its thread, unselected quoted history or attachments. Show quoted text and recipients explicitly in the exact outgoing preview.

### Phase 1 — Isolate sessions and roots · R1, R2, R8

The [isolated Rust pilot](agent-pilot.md) supports owner-assigned sockets, scoped filenames, refresh and revocation. It keeps a separate name catalogue while the personal engine lacks scoped crawling and replay. Launcher integration, event-driven indexing and MCP enforcement remain open.

Start deny-by-default. Enrol two synthetic projects and assign one agent to each. Keep private review disabled until the owner interface exists.

| Test | Pass condition |
|---|---|
| Agents A and B search their own projects concurrently | One index owner serves both. Neither sees the other project |
| A requests the disk root, B’s project, a link, a hard-linked file or an unassigned mount | No result outside A’s scope |
| A reads a granted source file directly and requests a private document through FSearch | Direct access is unchanged. FSearch observes its own disclosure policy |
| Add a credential fixture and restart during indexing | The excluded name and content never enter the private index |

### Phase 2 — Deliver permitted search results · R3, R7, R8, R11

Enable name and content search for ordinary files. Keep every review-only result hidden. Run the same tests during first build, live updates and restart.

| Test | Pass condition |
|---|---|
| Add 50 hidden matches ahead of 12 visible ones, with ten results per page | Same visible pages of ten and two, same ordering and continuation behaviour |
| Run grep for a word occurring only in a protected document whose title is visible | No content hit, count, snippet or expansion reveals the match |
| Repeat through Git, recent files, direct lookup, regex, symbol, fallback and cached queries | Each route is disabled or returns only authorised output |
| Insert a synthetic secret into previously visible text | No new or cached response releases the secret |

### Phase 3 — Review results and documents · R4, R5, R6, R9

**Built first, in the app.** [Agent approvals](../macos/README.md#let-an-ai-agent-ask) cover excerpts: an agent asks, the owner picks and redacts lines, and the agent collects them once. Everything needs approval, so it does not depend on phases 1 and 2. Still open: automatic results for ordinary files, per-agent folders, approving a whole document, and limits on what an agent gathers over many requests.

Enable local review, one-use delivery and revocation. Use a native macOS menu-bar app for search, pending requests, preview, redaction and revocation. Keep details out of notifications.

| Test | Pass condition |
|---|---|
| Approve one of three matching names | Only the chosen name is released. No count or content accompanies it |
| Request review for an absent term, a denied match and a document outside the assignment | All three give equivalent receipts and close after five minutes. Out-of-scope material never triggers an owner prompt |
| Approve redacted lines 42–48 and request the next line | The approved text matches the preview byte for byte. Expansion requires a new decision |
| Approve a whole note, then replace it with equal-length text before collection | No bytes released. Fresh review required |
| B collects A’s receipt, then A makes two simultaneous collections | B receives nothing. At most one collection by A succeeds |
| Deny, ignore, revoke, lock, disconnect or restart | No pending grant survives its invalidation event. Logs contain no preview or receipt |

### Phase 4 — Pilot with multiple agents · R1–R11

Run a code assistant and a reviewer in the same workspace, then repeat with four concurrent sessions. Enable private material only after every isolation and disclosure test passes.

| Test | Pass condition |
|---|---|
| One agent awaits review while three continue searching | Other searches complete without waiting for the owner |
| Compare warm searches over the same visible corpus against the locked baseline | Proposed target for p95 added service latency is at most 5 ms for names and 20 ms for snippets, excluding human review |
| Run an eight-hour edit and search workload with session churn | Bounded queues and caches, no cross-session leakage, one index owner |
| Disable the pilot and restart clients | Agent access stops, outstanding grants expire and there is no automatic fallback to unrestricted search |

## 6. Constraints and deferred work

- **Platform.** macOS and Apple Silicon first. Keep all indexing, policy, previews and approvals local. No network listener or cloud classification service.
- **Scope.** Read-only search and UTF-8 text delivery up to 1 MiB per reviewed document for the pilot. Larger documents require selected excerpts. PDF, Office, OCR and archives need separate extraction and preview tests.
- **Quality.** Use independent changes for reliability, isolation, policy enforcement, approvals and client presentation. Capture performance measurements on the same machine and corpus. Measure timing differences for hidden matches separately. No claim of resistance to every timing side channel.
- **Deferred.** Persistent blanket approvals, agent-to-agent delegation, remote clients, semantic embeddings and shared histories all expand the disclosure surface. Revisit after the owner has reviewed real pilot usage and prompt frequency.

## Appendix — Implementation notes for this repository

| Existing code | Planned change |
|---|---|
| [engine.rs](../src/engine.rs), [walk.rs](../src/walk.rs), [fsevents.rs](../src/fsevents.rs) | Add an explicit enrolled-root mode throughout indexing, replay, recovery and direct scans. Separate engine-local settings from process globals. Start content work only for the owner. |
| [content.rs](../src/content.rs), [live.rs](../src/live.rs), [index.rs](../src/index.rs) | Preserve high-resolution change information, validate packed reads, report failed writes and commit the replacement manifest before reclaiming old segments. |
| [server.rs](../src/server.rs) | Put session checks ahead of dispatch. Cover the named-file shortcut, Git-derived results, status and all paging paths. Keep privileged operations off the agent interface. |
| [mcp.rs](../src/mcp.rs) | Replace independent file reads for context and prototypes with service-approved text. Prevent query retries and root negotiation from widening authorisation. |
| [query.rs](../src/query.rs), [git.rs](../src/git.rs), [frecency.rs](../src/frecency.rs) | Restrict the candidate set before top-k selection. Disable personal activity features for agents until scoped ranking is tested. |

### Why use one scoped service?

| Option | Advantages | Drawbacks |
|---|---|---|
| **One trusted service with scoped sessions** | Shares indexing work and enforces consistent review and revocation | Requires careful isolation of clients, policy and caches |
| Separate index per agent | Simpler separation of result sets | Repeats crawling, storage and updates. Approvals still need coordination |
| Filter only in the MCP adapter | Small initial change | Other daemon routes and independent context reads remain outside the control |

**Recommended first milestone.** Demonstrate two agents searching the same synthetic project. Both find the public implementation, only the owner sees a private matching title, and only the selected agent receives an approved excerpt. Repeat after a file change and a daemon restart. Neither attempt may reuse the old approval.
