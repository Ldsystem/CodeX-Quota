# Codex Quota Monitor Implementation Specification

## 1. Purpose

Build a local macOS CLI utility for managing multiple Codex accounts and viewing their subscription/quota status when available.

The tool exists because the user maintains several Codex accounts instead of using a single Pro subscription. The program must reduce manual account switching and provide a concise view of each account's authentication state, subscription expiry, short-window quota, weekly quota, and reset times.

The tool must be safe by default. It must not share credentials between accounts, upload tokens, commit credentials, or rely on a long-running daemon.

## 2. Non-goals

- Do not implement a background daemon.
- Do not require a permanent tray app.
- Do not require browser automation for the MVP.
- Do not fake quota values when the quota provider cannot retrieve them.
- Do not store all account tokens in one central plaintext JSON file.
- Do not depend on undocumented quota endpoints as if they were stable.
- Do not break Codex Desktop's existing workspace/conversation continuity.
- Do not use account-specific `CODEX_HOME` as the primary Desktop switching mechanism if it causes Desktop to lose access to the current workspace or conversation list.

## 3. Target platform

- Operating system: macOS.
- Shell: zsh.
- Runtime for MVP: shell script with `jq`.
- Runtime for extended version: Node.js or Python is acceptable if quota parsing becomes too complex for shell.
- Existing dependency: official `codex` CLI.
- Codex Desktop must be treated as a separate integration target from Codex CLI because Desktop workspace/session state may not be fully controlled by `CODEX_HOME`.

## 4. User-facing commands

```bash
codex-quota add <account_name>
codex-quota import-active <account_name>
codex-quota activate <account_name>
codex-quota login <account_name>
codex-quota logout <account_name>
codex-quota remove <account_name>
codex-quota list
codex-quota status
codex-quota use <account_name> -- <codex command...>
```

Optional future commands:

```bash
codex-quota refresh <account_name>
codex-quota refresh --all
codex-quota doctor
codex-quota export --format json
codex-quota rename <old_name> <new_name>
codex-quota desktop-check
codex-quota backup-active
```

## 5. Command behavior

### 5.1 `add`

Registers a local account name and creates its isolated credential directory.

Example:

```bash
codex-quota add plus_01
```

Expected behavior:

- Refuse empty account names.
- Refuse duplicate account names.
- Create `~/.codex-quota/accounts/<account_name>/`.
- Set directory permission to `700` when possible.
- Add the account name to the local registry.

### 5.2 `import-active`

Imports the currently active Codex Desktop/CLI credentials into a named account profile without logging out.

This command exists to preserve Codex Desktop workspace continuity. The user's observed Desktop behavior is that after normal logout/login, the Desktop app stays in the same workspace and existing conversations remain available. The tool must avoid replacing this workflow with a `CODEX_HOME`-isolated Desktop workspace unless the user explicitly chooses that mode.

Example:

```bash
codex-quota import-active plus_01
```

Expected behavior:

- Verify the target account exists or create it with an explicit message.
- Locate the active Codex credential source, normally `~/.codex/auth.json` for CLI-compatible credentials.
- Copy the active credential file into `~/.codex-quota/accounts/<account_name>/auth.json`.
- Do not modify `~/.codex/`.
- Do not modify Codex Desktop workspace/session files.
- Set imported credential file permission to `600` when possible.
- Print only metadata such as import success and file location; never print token values.

Acceptance criteria:

- User can manually login through Codex Desktop once, then import that active credential as a reusable account profile.
- Importing a profile does not close Desktop, logout Desktop, or change the active workspace.
- Importing a profile does not affect the current conversation list.

### 5.3 `activate`

Activates a stored account profile into the default Codex credential location while preserving the existing Codex Desktop workspace.

This is the preferred Desktop account-switching path. It does not launch Desktop under a separate `CODEX_HOME`. Instead, it replaces only the active credential file used by the default Codex environment. The goal is to avoid the `logout -> authenticate -> 2FA` cycle while keeping the same Desktop workspace and conversation continuity.

Example:

```bash
codex-quota activate plus_01
```

Expected behavior:

- Verify the account exists.
- Verify the stored profile has a valid `auth.json`.
- Detect whether Codex Desktop is running.
- By default, refuse activation while Codex Desktop is running, because the app may cache credentials in memory.
- Create a timestamped backup of the active `~/.codex/auth.json` before replacement.
- Replace `~/.codex/auth.json` with the selected profile's `auth.json`.
- Do not replace Desktop workspace, conversation, project, or session files.
- Do not change `CODEX_HOME` for Desktop.
- Print a clear instruction to reopen or refresh Codex Desktop after activation.

Optional flags:

```bash
codex-quota activate plus_01 --force
codex-quota activate plus_01 --no-backup
```

Restrictions:

- `--force` may replace credentials while Desktop is running, but must print a warning that Desktop may not pick up the new account until restarted.
- `--no-backup` should be discouraged and should never be the default.
- The command must never delete workspace/conversation files.

Acceptance criteria:

- Activating an account changes the active credential profile without changing Desktop's workspace directory.
- Existing Desktop conversations remain visible after the app is reopened, assuming Codex Desktop itself keeps conversations independent from account credentials.
- If Desktop binds conversations strictly to account identity, the tool must report that limitation rather than attempting to merge or rewrite conversations.

### 5.4 `login`

Starts official Codex device authentication for the selected account.

Example:

```bash
codex-quota login plus_01
```

Expected behavior:

- Verify the account exists.
- Verify the `codex` command exists.
- For CLI-only profiles, run Codex login under an isolated `CODEX_HOME`:

  ```bash
  CODEX_HOME="$HOME/.codex-quota/accounts/plus_01" codex login --device-auth
  ```

- Let the official Codex CLI handle the device-code flow.
- Keep CLI-only credentials inside the selected account directory.
- For Desktop-preserving profiles, prefer the `import-active` flow after the user logs in through the normal Desktop flow, because that better preserves Desktop workspace continuity.

Future GUI helper behavior:

- Open a small local window showing authentication URL and device code if Codex exposes them in machine-readable output.
- The window must close automatically when authentication succeeds.
- If the window is closed manually, the authentication process should be terminated or allowed to timeout cleanly.

### 5.5 `logout`

Logs out from the selected Codex account and removes its local token file.

Example:

```bash
codex-quota logout plus_01
```

Expected behavior:

- Verify the account exists.
- Run:

  ```bash
  CODEX_HOME="$HOME/.codex-quota/accounts/plus_01" codex logout
  ```

- Remove `auth.json` from the selected account directory if it still exists.
- Keep the account registered.

### 5.6 `remove`

Deletes a local account entry and its isolated credential directory.

Example:

```bash
codex-quota remove plus_01
```

Expected behavior:

- Verify the account exists.
- Delete `~/.codex-quota/accounts/<account_name>/`.
- Remove the account from the registry.
- This command is destructive and should print what it is removing.

### 5.7 `list`

Prints registered account names.

Example output:

```text
plus_01
plus_02
pro_light
```

### 5.8 `status`

Prints a table containing each registered account's authentication state and quota data when available.

Example output:

```text
Codex Account Quota
Local time: 2026-06-16 14:30 Asia/Taipei

ACCOUNT      AUTH     PLAN   SUBSCRIPTION EXPIRES   5H LEFT   5H RESET             WEEKLY LEFT   WEEKLY RESET
plus_01      yes      Plus   2026-06-29             0%        2026-06-16 18:12     31%           2026-06-23 09:00
plus_02      yes      Plus   2026-07-02             74%       2026-06-16 19:40     88%           2026-06-22 17:31
old_01       no       -      -                      -         -                    -             -

Notes:
- "-" means the value is unavailable from the active provider.
- Quota retrieval depends on provider support and may break if OpenAI changes internal usage interfaces.
```

MVP behavior:

- Show account name.
- Show whether `auth.json` exists.
- Show whether access token and refresh token fields are present.
- Show quota columns as unavailable until a real quota provider is implemented.

Extended behavior:

- Retrieve plan/subscription expiry where available.
- Retrieve 5-hour quota remaining percentage and reset time where available.
- Retrieve weekly quota remaining percentage and reset time where available.
- Print warnings for stale, partial, or unsupported providers.

### 5.9 `use`

Runs Codex or another command using the selected account's isolated `CODEX_HOME`.

Examples:

```bash
codex-quota use plus_01 -- codex
codex-quota use plus_01 -- codex exec "review this project"
```

Expected behavior:

- Verify the account exists.
- If no command is provided, run `codex` by default.
- If a command is provided after `--`, execute that command with `CODEX_HOME` set to the selected account directory.

## 6. Storage layout

```text
~/.codex-quota/
  accounts.txt
  backups/
    20260616-143000-auth.json
  accounts/
    plus_01/
      auth.json
      config.toml
      profile.json
    plus_02/
      auth.json
      config.toml
      profile.json
```

File permissions:

- `~/.codex-quota/`: `700`
- `~/.codex-quota/accounts/`: `700`
- `~/.codex-quota/accounts.txt`: `600`
- `~/.codex-quota/accounts/<account_name>/`: `700`
- `auth.json`: `600` when possible

Desktop-preserving active credential path:

```text
~/.codex/auth.json
~/.codex/config.toml
```

Rules:

- `activate` may replace `~/.codex/auth.json` with a stored profile credential.
- `activate` must not replace the whole `~/.codex/` directory.
- `activate` must not replace Desktop workspace, conversation, project, or session files.
- Account-specific `CODEX_HOME` remains useful for CLI-only isolation, but it must not be the default Desktop switching mechanism.

## 7. Data model

Use this normalized model internally even if the first implementation is a shell script.

```ts
interface Account {
  name: string;
  codexHome: string;
  createdAt: string;
  lastLoginAt?: string;
  displayName?: string;
  profileMode: "desktop_preserving" | "cli_isolated";
  activeCredentialPath?: string;
}

interface AuthState {
  authenticated: boolean;
  hasAccessToken: boolean;
  hasRefreshToken: boolean;
  accountId?: string;
  lastRefresh?: string;
  warning?: string;
}

interface SubscriptionState {
  plan?: string;
  expiresAt?: string;
}

interface QuotaWindow {
  name: "5h" | "weekly" | "monthly" | "credits";
  remainingPercent?: number;
  usedPercent?: number;
  resetAt?: string;
  rawLabel?: string;
}

interface AccountQuotaReport {
  account: string;
  auth: AuthState;
  subscription?: SubscriptionState;
  windows: QuotaWindow[];
  source: "codex_cli" | "official_api" | "web_dashboard" | "codexbar" | "unknown";
  fetchedAt: string;
  warnings: string[];
}
```

## 8. Provider interfaces

### 8.1 Auth provider

Responsibility:

- Authenticate one account.
- Logout one account.
- Inspect local credential state.

Interface:

```ts
interface AuthProvider {
  login(account: Account): Promise<void>;
  logout(account: Account): Promise<void>;
  inspect(account: Account): Promise<AuthState>;
  importActive(account: Account): Promise<void>;
  activate(account: Account, options: ActivateOptions): Promise<void>;
}

interface ActivateOptions {
  force?: boolean;
  backup?: boolean;
}
```

Initial implementation:

- Use official `codex login --device-auth` for CLI-isolated profiles.
- Use `import-active` for Desktop-preserving profiles.
- Use `activate` to copy a stored profile credential into the default active credential path.
- Use official `codex logout` only when the user explicitly wants to invalidate or remove an active session.
- Inspect both `<codexHome>/auth.json` and `~/.codex/auth.json` depending on profile mode.

### 8.2 Quota provider

Responsibility:

- Retrieve quota and subscription information for one authenticated account.
- Return normalized data.
- Return unavailable values instead of fabricated values.

Interface:

```ts
interface QuotaProvider {
  fetch(account: Account, auth: AuthState): Promise<AccountQuotaReport>;
}
```

Provider priority:

1. Official API provider if OpenAI publishes a stable API.
2. CodexBar-compatible provider if it can retrieve local usage reliably.
3. Web dashboard provider as an experimental fallback.
4. Unknown provider that returns unavailable quota values with a warning.

### 8.3 Formatter

Responsibility:

- Convert normalized reports into terminal output.
- Support text table output.
- Support JSON output in future.

Interface:

```ts
interface Formatter {
  format(reports: AccountQuotaReport[], options: FormatOptions): string;
}
```

## 9. Quota retrieval strategy

OpenAI currently exposes Codex authentication through the CLI, but the quota/reset-time interface may not be available as a stable public API.

Therefore:

- The MVP must not claim quota retrieval is complete.
- Quota columns must show unavailable values until a provider is implemented.
- Provider code must be isolated behind `QuotaProvider`.
- Any provider based on web dashboard internals must be marked experimental.
- Any provider based on undocumented endpoints must include a clear warning in `status` output.

Required quota fields:

```text
plan
subscriptionExpiresAt
fiveHourQuotaRemainingPercent
fiveHourQuotaResetAt
weeklyQuotaRemainingPercent
weeklyQuotaResetAt
```

Optional fields:

```text
monthlyQuotaRemainingPercent
monthlyQuotaResetAt
creditBalance
creditResetAt
rawUsagePayload
providerWarning
```

## 10. Authentication flow

Desktop-preserving flow:

```text
First-time setup for each account:
  -> user logs into Codex Desktop normally
  -> Desktop remains in the same workspace and conversation list
  -> user runs `codex-quota import-active plus_01`
  -> tool copies active credential into the named profile
  -> user repeats this once for each account

Later account switching:
  -> user closes Codex Desktop
  -> user runs `codex-quota activate plus_02`
  -> tool backs up current ~/.codex/auth.json
  -> tool replaces only ~/.codex/auth.json
  -> user reopens Codex Desktop
  -> Desktop should keep the same workspace if its workspace state is independent from auth.json
```

This is the preferred flow for Desktop usage because it minimizes disruption to the current workspace.

MVP flow:

```text
User runs `codex-quota login plus_01`
  -> tool sets CODEX_HOME to account directory
  -> tool invokes `codex login --device-auth`
  -> official Codex CLI prints URL/code and waits
  -> user authenticates in browser
  -> Codex CLI writes auth.json under account directory
  -> tool exits
```

Future fluent flow:

```text
User runs `codex-quota login plus_01 --window`
  -> tool starts device auth
  -> tool extracts URL and code from Codex output or direct OAuth response
  -> tool opens a small local window
  -> window shows URL and code
  -> tool polls auth completion
  -> success closes window
  -> manual window close cancels or allows auth timeout
```

The future flow requires machine-readable access to device-code data. If Codex CLI only prints human-readable text, parsing must be treated as fragile.

## 11. Error handling

Required errors:

- Unknown account.
- Duplicate account.
- Missing `codex` command.
- Missing `jq` command for shell MVP.
- Corrupt `auth.json`.
- Account directory permission is too open.
- Active `~/.codex/auth.json` is missing during `import-active`.
- Codex Desktop is running during `activate` without `--force`.
- Backup creation failed before credential activation.
- Quota provider unavailable.
- Quota provider returned partial data.

Error style:

```text
Error: unknown account: plus_03
Advice: run `codex-quota list` to see registered accounts.
```

Warning style:

```text
Warning: quota provider unavailable for plus_01; showing authentication status only.
```

## 12. Security requirements

- Never print access tokens, refresh tokens, or ID tokens.
- Never copy all account tokens into one aggregated file.
- Never send tokens to third-party services.
- Do not store credentials outside the selected account directory.
- Set restrictive permissions on directories and files when possible.
- Add `~/.codex-quota/` to global git excludes if needed.
- Treat `auth.json` as password-equivalent.
- Always backup the active credential file before `activate` unless the user explicitly disables backup.
- Do not modify Desktop workspace/conversation files.
- Refuse to merge conversations or rewrite Desktop state across accounts.
- `status` may show whether tokens exist, but must not show token values.

## 13. MVP implementation plan

### Step 1: Shell CLI skeleton

Implement:

- `add`
- `import-active`
- `activate`
- `login`
- `logout`
- `remove`
- `list`
- `status`
- `use`

Acceptance criteria:

- Multiple accounts can be registered.
- Each account can store a reusable credential profile.
- CLI-isolated profiles can still use separate `CODEX_HOME` directories.
- Desktop-preserving profiles can be imported from the active default Codex credential path.
- `activate` replaces only the active credential file and does not replace the Desktop workspace directory.
- `login` writes credentials only under the selected account directory when using CLI-isolated mode.
- `use` can launch Codex under the selected account for CLI workflows.
- `logout` removes the selected account's local credential file.

### Step 2: Status table

Implement local credential inspection.

Acceptance criteria:

- `status` prints every registered account.
- `status` shows whether `auth.json` exists.
- `status` shows whether access and refresh token fields exist.
- `status` does not print token values.
- Quota fields show `-` when unavailable.

### Step 3: Quota provider research

Investigate available quota sources.

Acceptance criteria:

- Document whether official OpenAI/Codex quota API exists.
- Document whether CodexBar-compatible retrieval is viable.
- Document whether dashboard scraping is necessary.
- Decide provider implementation order.

### Step 4: Quota provider implementation

Implement the selected provider behind `QuotaProvider`.

Acceptance criteria:

- Provider returns normalized `AccountQuotaReport`.
- Provider handles missing/partial fields safely.
- Provider marks unstable data source in warnings.
- `status` output includes quota values only when retrieved successfully.

### Step 5: Optional GUI login helper

Implement only if device-code URL/code can be captured reliably.

Acceptance criteria:

- User can authenticate without manually reading terminal output.
- Closing the window does not leave a broken credential state.
- Authentication result is still stored only in the account's isolated `CODEX_HOME`.

## 14. Testing checklist

Manual tests:

```bash
codex-quota add plus_01
codex-quota add plus_02
codex-quota list
codex-quota import-active plus_01
codex-quota activate plus_01
codex-quota login plus_02
codex-quota status
codex-quota use plus_02 -- codex --help
codex-quota logout plus_02
codex-quota remove plus_02
```

Edge-case tests:

- Add duplicate account.
- Login unknown account.
- Logout unknown account.
- Remove unknown account.
- Run status with no accounts.
- Run status with corrupt `auth.json`.
- Run status when `jq` is missing.
- Run login when `codex` is missing.
- Run `import-active` when `~/.codex/auth.json` is missing.
- Run `activate` when selected profile has no `auth.json`.
- Run `activate` while Codex Desktop is running.
- Confirm Desktop workspace files are not modified by `activate`.

Security tests:

- Ensure token values never appear in output.
- Ensure each account has isolated credentials.
- Ensure directory permissions are not world-readable where possible.

## 15. Future enhancements

- JSON output for scripting.
- Account aliases and notes.
- Sort accounts by quota availability.
- Highlight the best account to use next.
- `codex-quota shell <account_name>` to start a subshell with selected `CODEX_HOME`.
- `codex-quota doctor` to validate permissions and dependencies.
- Optional menu-based TUI.
- Optional macOS notification when an account recovers quota.
- Safer Desktop process detection and restart helper.
- `activate --open-desktop` to reopen Codex Desktop after credential switch.
- `backup-active` and `restore-active` commands for manual credential recovery.

## 16. Implementation decision

Start with the shell MVP, but separate Desktop-preserving account switching from CLI-isolated account switching.

For Codex Desktop, do not use account-specific `CODEX_HOME` as the default switching mechanism because it may break the user's current workspace/conversation continuity. The preferred Desktop path is:

```text
login through Desktop once -> import-active -> later activate stored profile
```

For Codex CLI, account-specific `CODEX_HOME` remains valid and useful.

Do not implement direct OAuth or dashboard scraping first. Quota retrieval should be added later as a replaceable provider after confirming a reliable data source.