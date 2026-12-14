# Choose a model in the terminal

Press **Ctrl+L** from the prompt to browse models without losing your draft. You can also submit `/model` or `/models`. The tree and session browser keep their own Ctrl+L filters.

| Key | Result |
| --- | --- |
| Alt+M / Alt+Shift+M | Cycle forward or backward through available models, wrapping at either end |
| Tab / Shift+Tab in the picker | Filter by source or return to all sources |
| Ctrl+R | Fetch the selected source again. In the all-sources view this queries the active provider |
| Up / Down, Page Up / Page Down, Home / End | Move through matches |
| Left / Right | Move the search cursor. With an empty search or after navigating into the list, adjust the highlighted model's effort |
| Enter | Apply the highlighted choice |
| Esc or Ctrl+C | Close the picker and discard tentative changes |

Search matches words in the display name, provider and ID. For example, type `/model team large` and press **Tab** to open a prefilled search. Cancelling preserves the command. Pressing Enter directly on `/model ID` keeps Pylon’s existing shortcut for saving a literal model ID on the current provider. In the picker, an unmatched single token offers a custom ID. A slash within an ID belongs to that model.

## Sources and scope

Opening the picker or cycling requests the current provider's model list. Pylon also reads the user's local catalog and available credentials. Filtering sources alone makes no requests to other providers. To discover a different provider's remote models, select it with Tab and press Ctrl+R. The next lookup replaces the previous remote list. Offline launches skip remote discovery.

A source that requires sign-in stays visible if it has local catalog entries. Use [provider login](provider-login.md) to configure it, then reopen the picker. The picker never starts a login on its own. An invocation key belongs to its original provider. Selecting another source resolves that source's own credentials. Subsequent prompts can send conversation history to the selected provider.

Cycles and cross-provider selections use the current client's session override. They leave saved defaults alone. A same-provider selection uses the existing `/model` save behavior, including a local override when launched with model options. Wait for the confirmation before sending the next prompt. The daemon may reject a scoped change while a turn is still running.

Cycles use provider order followed by locally listed models, skipping unavailable sources. The picker ranks available sources first, favors the current model and recent choices, and compares numeric versions in search results. Recent choices live in memory for this client. You can seed the order with `recentModels` in `$PYLON_HOME/settings.json`, using full IDs such as `team/gateway/large-2`. The picker and cycles check [allowedModels](model-routing.md) and report a blocked choice. This is a selection preference. The direct `/model ID` command and other clients retain their own behavior.

## Effort and rates

Effort edits stay with each provider and model until you confirm a selection. Unsupported levels move to the nearest higher option, then the nearest lower one. `default` lets the provider choose. Prime's `off` appears as `none`. An empty reported list or an off-only model has no adjustable effort. The `/effort` and `/thinking` suggestions use the loaded catalog for the active provider.

You can describe private models in `$PYLON_HOME/models.json`. This example enables two levels on one model and disables the effort control on another.

```json
{
  "providers": {
    "team": {
      "models": [
        { "id": "gateway/large-2", "name": "Large", "reasoning_levels": ["low", "high"], "contextWindow": 64000 },
        { "id": "quick", "reasoning": false }
      ]
    }
  }
}
```

For a Prime `thinkingLevelMap`, explicit nulls disable levels. A wired mapping can enable thinking even when `reasoning` is false. Levels above high need an explicit mapping. The terminal reads local declarations at startup and on `/reload`. It also uses the active provider's last model list and a built-in subset of the Prime catalog. The native adapter limits the final choices. An unknown model keeps the saved preference, marked with `?` in the footer when unverified. Load `/models` or declare the model locally to enable explicit choices.

### Change thinking or service tier

Submit **/effort** or **/thinking** to open the same picker. A check marks the current level. Type or paste to search names and descriptions. Up and Down wrap, Page Up and Page Down jump to the ends, and a click highlights a row. Press Enter or Space to apply, or Esc or Ctrl+C to cancel. The picker honors `tui.select.*`, editor bindings and `app.clear`. Ctrl+T still controls transcript visibility.

You can also submit `/effort high` or `/thinking off`. Arguments ignore case. Partial and unsupported names leave the setting unchanged. Use `/effort default` to clear the override even if the model has no known levels. The standalone command never rounds a typed value to a nearby level.

**/tier** reports the configured tier and opens argument completion. **/fast** switches between `priority` and `default`. A confirmed priority selection shows `fast` in the footer. Both commands follow the same session or saved scope as model changes. A confirmation reflects the daemon's setting. Actual billing and availability depend on the provider.

| Target | Selectable tiers |
| --- | --- |
| OpenAI Responses on GPT-5.4, GPT-5.5, GPT-5.6, GPT-5.6-* or GPT-6-astra | default, flex, priority, auto |
| Codex Responses on the same IDs | default, priority, auto |
| OpenRouter Chat Completions with a model selected | default, flex, priority |
| Other or unrecognized targets | auto, default |

Pylon keeps its existing `auto` reset on other providers. The terminal uses the public provider ID and endpoint to identify routing. It cannot check account entitlements or identify every proxy. It hides `/fast` when priority is unavailable. These settings commands do not start discovery or send a model prompt.

Wide terminals show base USD rates per million tokens for input, cached input and output. The picker shares [price rules](usage-costs.md) with usage accounting. Endpoint-specific rates require a confirmed active endpoint. Unknown prices are labeled, and a configured zero stays zero.

## Copy a login URL and rebind keys

During a pending device or browser login, press **c** with an empty prompt or **Alt+C** with a draft. Pylon sends only the URL from the active login instructions to the terminal through OSC 52. A separate device code stays out of that copy. The URL itself can contain private state. Your terminal controls clipboard access. Esc with an empty prompt cancels the pending authorization after its URL appears. You can also submit `/login cancel`.

Set overrides in `$PYLON_HOME/keybindings.json` or the workspace's `.pylon/keybindings.json`, then run `/reload`. A string sets one key, an array sets alternatives and an empty array disables the action. Check `/hotkeys` for the effective bindings. For terminals that intercept Alt combinations, one possible layout is

```json
{
  "app.model.select": "ctrl+y",
  "app.model.cycleForward": "f6",
  "app.model.cycleBackward": "f7",
  "app.clipboard.copyLoginUrl": ["c", "f8"]
}
```

## Reference

Prime Agent `35ca7fa` implements browsing and effort edits in `crates/pa-tui/src/model_picker/` and `session_ui/model_picker.rs`. See also `effort_picker.rs`, `choice_picker.rs`, `session_ui.rs`, `keybindings/definitions.rs`, `auth_panel.rs`, `crates/pa-daemon/src/setting_switches.rs` and `crates/pa-types/src/ai/thinking_levels.rs`. Pylon's loopback terminal tests are in `tests/model_picker.test.ts` and `tests/model_settings.test.ts`.
