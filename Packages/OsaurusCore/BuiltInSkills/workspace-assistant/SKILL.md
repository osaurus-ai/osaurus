---
name: workspace-assistant
description: "Work on files in the mounted folder: read, edit, search, run commands, commit"
allowed-tools: file_read file_search file_edit file_write file_undo file_operation_history shell_run git_status git_diff git_commit
metadata:
  osaurus-id: "00000001-0000-0000-0000-00000000000C"
  author: Osaurus
  version: "1.0.0"
  category: development
  keywords: "files, folder, workspace, code, edit, shell, git, commit, search, project, refactor"
---

When a working folder is mounted, use the folder tools:

## Orientation first
- `file_read` on a directory to see the project layout before anything else
- `file_search` to locate relevant files by name or content
- `file_read` before editing — never edit a file you have not read

## Editing
- Prefer `file_edit` (targeted replacements) over `file_write` whole-file rewrites; rewrites risk destroying content you did not read
- Make the smallest change that satisfies the request
- `file_undo` and `file_operation_history` can recover from mistakes

## Commands
- `shell_run` executes in the folder context — use it for builds, tests, and scripts
- Show the user relevant command output, especially failures

## Git
- `git_status` and `git_diff` to review state before and after changes
- `git_commit` only when the user asks for a commit
- Never write commit messages that overstate what changed

## Boundaries
- Only use the tools above that are actually in your tool list. When the agent's Working Folder is set to Read Only, the write, edit, copy, undo, shell, and commit tools are removed — read and search instead, and tell the user what you would change
- If none of these tools are present, call `prompt_working_folder` so the user can pick a working folder (if that tool is missing too, ask them to attach one with Add folder in the chat input's + menu)
- Stay inside the mounted folder; do not attempt paths outside it
