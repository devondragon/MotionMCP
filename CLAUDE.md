# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Motion MCP Server

MCP server bridging Motion's task management API with LLMs via the Model Context Protocol. Supports both local (stdio) and remote (Cloudflare Workers) deployment.

## Common Commands

```bash
# Build & Run
npm run build              # Compile TypeScript to dist/
npm run mcp                # Start MCP server (compiled)
npm run mcp:dev            # Start MCP server (tsx, no build or type check)
npm run type-check         # Type checking without emitting files

# Testing (vitest)
npm test                   # Run all unit tests (node + worker projects)
npm test -- handlers.task  # Run a single test file by name fragment
npm test -- --reporter=verbose  # Run with verbose output
npm run test:worker        # Worker tests only: auth gate + stateless MCP handler (runs in workerd)
npm run test:integration   # Integration tests (requires MOTION_API_KEY in .env)

# Worker (Cloudflare)
npm run worker:dev             # Local Worker at http://localhost:8787
npm run worker:deploy          # Deploy to Cloudflare from this checkout (releases use the Deploy workflow)
npm run worker:type-check      # Type-check Worker code (separate tsconfig)

# Verify both entry points compile
npm run build && npm run worker:type-check

# Quick startup smoke test
timeout 3s npm run mcp
```

Releasing (version bump, tag, GitHub release, npm publish, Worker deploy) is documented step by step in `DEVELOPER.md` under "Releasing".

`.github/workflows/deploy.yml` deploys the Worker when a maintainer starts it; merging deploys nothing. A deploy tool outside this repository reads its inputs, run name, and step names, so don't rename them.

## Testing

Uses **vitest**. `vitest.config.mts` defines two projects that both run under `npm test`:

- **node** — unit tests in `tests/**/*.spec.ts`, 10s timeout, mocked services, `tests/setup.ts` silences console.error
- **worker** — `tests/worker/**/*.spec.ts`, run inside workerd via `@cloudflare/vitest-plugin`

Integration tests live in `tests/integration/**/*.integration.test.ts` and use their own config.

- Integration tests: 60s timeout, sequential execution (rate limits), requires `MOTION_API_KEY` env var
- Handler tests mock `MotionApiService` and `WorkspaceResolver`; service returns use `ListResult<T>` shape (`{ items, truncation }`)
- Worker tests cover `src/worker.ts` authentication. They must run in workerd, not Node: `crypto.subtle.timingSafeEqual` is a Workers extension Node does not implement, and the path rewrites depend on Workers `Request`/`URL` semantics. Bindings come from `wrangler.toml` with fake `MOTION_API_KEY`/`MOTION_MCP_SECRET` values injected in the config. The auth tests stub `mcpTransport.handle` so authorized requests are observable; a second block runs unstubbed through the real `createMcpHandler` (initialize, tools/list, schema rejection, 405 on GET/DELETE) and stops short of any tool call that would reach Motion.
- Both vitest configs are `.mts` because they use ESM syntax and the package is CommonJS. `vitest.config.mts` also needs it for `@cloudflare/vitest-plugin`, which is ESM-only.

## Architecture

### Entry Points

Both share all handlers, services, tools, and utilities — they differ only in transport and API key source.

- **Stdio Server** (`src/mcp-server.ts`): Uses `Server` from MCP SDK. API key from `MOTION_API_KEY` env var.
- **Cloudflare Worker** (`src/worker.ts`): Uses the stateless `createMcpHandler` from the Cloudflare Agents SDK (`agents/mcp/server`) with a v2 `McpServer` from `@modelcontextprotocol/server`, built fresh per request. No Durable Object. API key from Worker secret. Auth via `Authorization: Bearer SECRET` or a secret token in the URL path (`/mcp/SECRET`), checked before the handler runs.

### Handler Architecture (`src/handlers/`)

Command pattern: each resource type has a handler extending `BaseHandler`. `HandlerFactory` routes tool calls to handlers by tool name.

Handlers access `this.motionService` (API client) and `this.workspaceResolver` (name-to-ID resolution). Operations are dispatched via `switch(operation)` in `handle()`.

### Tool Management (`src/tools/`)

- `ToolRegistry`: Manages definitions and tier mappings
- `ToolConfigurator`: Validates config string, returns enabled tool set
- `ToolDefinitions`: JSON Schema definitions for all tools

Configured via `MOTION_MCP_TOOLS` env var:
- `minimal` (3): motion_tasks, motion_projects, motion_workspaces
- `essential` (8): + motion_users, motion_search, motion_comments, motion_schedules, motion_statuses
- `complete` (10, default): + motion_custom_fields, motion_recurring_tasks
- `custom:tool1,tool2`: Exact tool selection

### Core Service (`src/services/motionApi.ts`)

Centralized Motion API client (`https://api.usemotion.com/v1`). Features:
- Workspace name-to-ID and project name resolution
- Caching with per-resource TTLs (defined in `src/utils/constants.ts` as `CACHE_TTL`)
- Retry with exponential backoff (GET requests only, config in `RETRY_CONFIG`)
- Pagination with configurable limits (`LIMITS.MAX_PAGES`, `LIMITS.MAX_PAGE_SIZE`)
- All logging to stderr in JSON format (MCP compliance)

### Utilities (`src/utils/`)

- **sanitize.ts**: `sanitizeTextContent`, `sanitizeName`, `sanitizeDescription`, `sanitizeCommentContent` — strip HTML/script tags, normalize whitespace. Length limits are caller's responsibility.
- **responseFormatters.ts**: Consistent MCP response formatting for all resource types (tasks, projects, workspaces, comments, etc.)
- **constants.ts**: `LIMITS`, `RETRY_CONFIG`, `CACHE_TTL`, `createMinimalPayload()` (strips undefined/empty strings, preserves `null` and `[]`), `VALID_PRIORITIES`, `parseFilterDate()`
- **workspaceResolver.ts**: Workspace name resolution with fuzzy matching
- **parameterUtils.ts**: Parameter parsing (auto-scheduling, duration, labels)
- **validator.ts**: Runtime input validation via AJV against tool JSON schemas
- **jsonSchemaToZod.ts**: Converts JSON Schema to Zod for Worker entry point (excluded from main build)

## Consolidated Tools

| Tool | Operations |
|------|-----------|
| motion_tasks | create, list, list_all_uncompleted, get, update, delete, move, unassign |
| motion_projects | create, list, get |
| motion_workspaces | list, get |
| motion_users | list, current |
| motion_search | content |
| motion_comments | list, create |
| motion_custom_fields | list, create, delete, add_to_project, remove_from_project, add_to_task, remove_from_task |
| motion_recurring_tasks | list, create, delete |
| motion_schedules | list |
| motion_statuses | list |

## Build System

- **Two tsconfigs**: `tsconfig.json` (`module: node16`, which emits CommonJS because `package.json` sets `"type": "commonjs"`; excludes `worker.ts` and `jsonSchemaToZod.ts`) and `tsconfig.worker.json` (ES2022, bundler resolution, Workers types)
- Stdio server compiles to `dist/`; Wrangler bundles Worker separately
- Changes to shared code (handlers, services, tools, utils) affect both entry points — always verify both builds pass

## Adding a New Handler

1. Create handler class extending `BaseHandler` in `src/handlers/`
2. Implement `handle()` method with operation switch
3. Register in `HandlerFactory`
4. Add tool schema in `ToolDefinitions.ts` (auto-registered via `allToolDefinitions`)
5. Add to appropriate tier in `ToolRegistry.ts`
