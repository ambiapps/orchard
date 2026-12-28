---
date: 2026-12-28
decided-by: César
status: accepted
areas: [delete pipeline, confirmation, onDeleteCommand, removeClient, decline, App Store Connect key, removeBuilderLink, requestApprovalAgain, clearLog, Confirmation]
source: ambiapps/orchard#44
---

# Destructive actions ask for confirmation

## Decision

Every action that deletes something the user can't easily get back asks first, in an alert that
names the item and says what's lost: deleting a pipeline (Delete key, Edit > Delete and the context
menu), removing an approved client, declining a pairing request, removing the App Store Connect
key, removing a builder link that isn't empty, asking a builder again when other builders may have approved
this Mac, and clearing a pipeline's log. The alert has a destructive button and Cancel; Escape
cancels and Return doesn't confirm. It acts on the item it was opened for, whatever the selection
is by then. The confirmation is in the views; the `AppStore` and `PipelineRunner` methods act
directly.

Actions that are easy to reverse don't ask: disabling a pipeline, cancelling a run, unticking a
device, turning a setting off.

## Why

An owner selected a pipeline, pressed Delete by accident and lost it at once, with no undo.

## Rejected

- Undo, or a trash for deleted pipelines: more than this needs.
- `runModal()` or `NSAlert` run modally: blocks the main actor, so every pipeline stops while it's open.
- Making Cancel the default button: SwiftUI then no longer gives it Escape.
