# Private agent pilot

The Rust library exposes `fsearch::agent::Owner`. A trusted launcher creates one owner, enrols canonical project paths, assigns a project to each client and hands each client only the socket returned by `connect`. The socket is the session capability. The launcher must prevent descriptor inheritance by other clients. An agent with a copy of another agent’s socket could use that connection.

The pilot has no public listener. No agent can enrol, refresh, assign or revoke through the wire protocol. Each request is one UTF-8 JSON line of at most 4096 bytes including LF.

```json
{"find":"parser","scope":"src"}
```

The response is a JSON array of up to 50 relative filenames in lexical order. Omit scope to search the assigned project. Invalid requests and disallowed scopes return an empty array. Overlong requests close the connection. Reassignment, revocation, removing the root and dropping the owner invalidate previous grants.

## Limits

- Use synthetic projects only. This is an isolated library pilot. Neither the personal daemon nor existing MCP clients are protected by it. Direct filesystem permissions are unchanged.
- Each enrolled project has a shared in-memory name catalogue. Call `refresh` after additions or edits. Search rechecks candidate identity, version and eligibility. Changed files stay hidden until refresh. There is no watcher, content search, file retrieval, approval or private result channel yet.
- The pilot allows a narrow set of ASCII source and text paths, a maximum depth of 64 and UTF-8 files up to 1 MiB. It skips hidden paths, symlinks, multiply linked files, different devices, selected sensitive names and common secret markers. These heuristics can miss sensitive data and reject harmless files. Use explicitly public test roots. Do not enrol real private documents.
- Run `cargo test --locked --lib agent::` on macOS. Tests use disposable directories, real sockets and synthetic files.
