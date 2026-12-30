# Orchestrator agent mode

Agent mode is a beta. It is off by default, and the Orchestrator works as before until you turn it on.

In agent mode the Orchestrator does the work itself, in one continuous conversation, and can change your Osaurus setup itself, with your approval. In the default mode, described in [ORCHESTRATOR.md](ORCHESTRATOR.md), the Orchestrator is a router that hands each request to another agent.

## Turn it on

Settings… (⌘,) → Agents → Orchestrator → Mode → **Agent Mode**.

Once you have turned it on there, you can switch between the two modes without opening Settings: use the mode menu next to the model picker in the composer, or **Switch to Router Mode** and **Switch to Agent Mode** in the ⋯ menu of the Orchestrator's row in the sidebar.

- Each mode keeps its own conversations. Turning the flag on shows the agent mode conversation, and turning it off brings your chats back exactly as you left them. Nothing is merged, imported, or deleted.
- The mode cannot be changed while a reply or a background task is running, or while a question from the Orchestrator is waiting for your answer.
- Agent mode depends on a model that chooses and calls tools reliably. It has been tested with a 27B-class cloud model only, not with local or smaller models.

## How the two modes differ

| | Router mode (default) | Agent mode (beta) |
| --- | --- | --- |
| Who does the work | Other agents, chosen by the Orchestrator | The Orchestrator, with helpers for long or specialised work |
| Conversations | Separate chats that you start and manage | One conversation that folds into topics |
| Osaurus settings | Handed to the Configurator | Read and changed by the Orchestrator, with your approval |
| Installed capabilities | Reached through agents and workflows | Reached directly, through one tool |
| Sidebar | The Orchestrator with its chats, projects, agents | The Orchestrator with its topics, and agents once they exist |

## One conversation, folded into topics

The Orchestrator has one conversation in agent mode, so there is no New Chat. You keep talking, and the conversation organises itself. When you want a clean slate, use [Start fresh](#start-fresh).

- **Folding.** When the conversation nears its budget, older exchanges are grouped by topic and folded. Each topic becomes one row in the conversation and one entry under the Orchestrator in the sidebar.
- **Open and close.** Click a topic, in the conversation or in the sidebar, to open it, and click it again to close it. An open topic also ends with **Close topic**. **Current chat** in the sidebar goes to the newest message.
- **Folding deletes nothing.** A fold keeps the original messages. Open a topic to read them. Messages go only when you choose Discard or Delete Topic.
- **The Orchestrator can look inside.** It sees a short summary of recently folded topics, only the title of older ones, and nothing of the oldest. With `read_fold` it can search and read the original messages of all of them when a question needs a detail.
- **Folding stays out of your way.** Folds are prepared in the background, and applied while you are away or when you send your next message. Sending a message stops the preparation, and it goes on after the reply. You wait for a fold only if the budget is completely full.
- **Your chosen model writes the folds.** If its provider is not connected, folding waits until it is.
- **Cache friendly.** Between folds the prompt only grows, so a model can reuse its cache from one turn to the next. A fresh start or a deleted topic changes it once. The other exception is an update to the capability list or the notes, which is also applied while you are away.

## Start fresh

Start fresh acts on everything that came after your last fresh start and is not in a topic yet. It is at the top of the context window popover, which opens from the usage ring in the composer, and takes the place of Compact conversation there. It is available from your first message on, but not while a reply is running. Conversations from before this feature count their existing topics as filed.

### Save as topic

- Files those messages as one topic, and clears them from the Orchestrator's context at once. They stay in the conversation, inside the topic.
- You do not wait. The topic shows as saving until your model has written its title and summary, and you can go on in the meantime.
- Topics that folding already made from those messages stay as they are. Only the rest is filed.
- `/compact` does the same.

The Orchestrator still sees the summaries of saved topics and can open them. A summary that is ready after you have sent another message goes along with your next one, so earlier requests do not change.

### Discard

Removes every message since your last fresh start, after a confirmation. This cannot be undone. It also removes:

- the topics that folding made from those messages
- what memory learned only from them, their entries in search, and the notes written from them

If a removed fact had replaced an older one, the older one comes back.

### Rename or delete a topic

Both are in the menu of a topic's row, in the conversation and in the sidebar.

- **Rename** shows at once. It reaches the Orchestrator at the next fold, or while you are away.
- **Delete Topic…** removes the topic's messages and its summary, after a confirmation. The topic can no longer be opened, searched, or read with `read_fold`. This cannot be undone.
- **Also remove what memory learned from this topic** is a checkbox in that confirmation, off by default. With it on, the topic's memory entry goes too, with the facts and notes that came only from it. A fact that something else also supports is kept.
- Osaurus has no record of which facts came from messages older than this feature. For those, the checkbox removes only the topic's memory entry, and the confirmation says so.

### Delete the whole conversation

The conversation is also listed in All chats. Deleting it there, or from its tab, removes every message and every topic, after a confirmation, and an empty conversation takes its place. What memory learned stays, as with any other chat you delete.

Deleting it on one of your devices deletes it on the others when they sync.

### What Discard and Delete do not remove

- Configuration created in those messages. Its history stays too, with the request shown as "Conversation removed". History from before this feature keeps its text.
- What an external memory provider has stored.
- Chats that helper agents had on their own.
- Copies on your other devices, until they next sync. A device you removed from your account keeps its copy.
- What memory on another Mac has learned, and notifications already on a phone.
- What Insights has recorded. Its activity log keeps the requests and replies, including those of removed messages. It can only be cleared as a whole: Insights → ⋯ → Clear Activity Log.
- A detail that another topic repeats. It stays with that topic. The confirmations do not list this one.

## Capabilities

Skills, workflows, agents, and the tools of MCP servers and plugins are capabilities. In agent mode the Orchestrator reaches the ones it is allowed to use through one tool, `capability`, so its tool list stays about the same size however much you install. It also has a fixed set of its own tools, for example for web search, the time, Osaurus settings, and delegation (`run_workflow`).

- **Index.** The Orchestrator sees one line per installed capability, saying when to use it.
- **Describe, then invoke.** `describe` returns a capability's arguments and `invoke` runs it. Invoking a capability that has not been described returns its arguments and does not run it.
- **Discover.** `discover` searches the index when the right capability is not obvious.
- **Frequently used MCP and plugin tools** are promoted to direct tools, so they take one step. Promotion happens while you are away. Skills, workflows, and agents are not promoted.
- **Missing details.** The Orchestrator is instructed to ask when a capability needs a value you have not given, and to say what it assumed if it goes ahead without asking.

## Your setup stays readable

The Orchestrator can inspect and change Osaurus configuration, so you can set things up by asking.

- **Every change needs your approval.** A change is shown on an approval card with Cancel and Apply Changes. Nothing applies until you choose Apply Changes, and there is no way to approve changes in advance.
- **History.** Each change records who made it, the request behind it, and the conversation it came from. Settings… (⌘,) → Agents → Configurator → Configuration History lists the changes and can revert to an earlier version, after the same approval card. You can also ask the Orchestrator to undo a change. Going back to an earlier version restores settings, but does not delete an agent or automation that was added since.
- **Things that repeat become named objects.** The Orchestrator is instructed to set up repeating work as an automation, agent, or workflow with a one-sentence description, and to leave nothing behind after a one-off task.
- **Problems are reported.** It is also instructed to say so when a part of your setup that a request depends on is failing.

## Delegation

The Orchestrator is instructed to handle quick work itself, such as the time, arithmetic, and short lookups, and to delegate only long self-contained work, parallel work, or work that needs another agent's tools or folder.

- It writes a brief for each delegated task: goal, inputs, constraints, and expected output.
- It checks the result against the brief and reports it in its own words.
- When you ask for a workflow, or agree to save repeating work as one, the Architect builds it.

## Notes and memory

- **Notes.** The Orchestrator keeps a short notes file for lasting preferences and ways of working, written with `working_notes`. New notes join its prompt after you have been away for a while.
- **Memory is shared between the modes.** Something you said in a router mode chat can come up in agent mode, and the reverse.
- **Agents are shared too.** Agents you created in router mode appear in the agent mode sidebar.

## Beta limits

These limits are deliberate and stay in place during the beta.

- **No Apple app tools, including Mail, Messages, and Shortcuts.** The Orchestrator cannot use them itself in agent mode. An agent that has an Apple app turned on can still use it when the Orchestrator hands it a task.
- **Approval on every configuration change,** with no "always allow".
- **One window.** Only one window shows the agent mode conversation. Other windows are hidden while agent mode is on and return in router mode.
- **Topics stay on this Mac.** Your other devices show the conversation's messages without topics. Start Fresh, Rename, and Delete Topic are only on the Mac.
- **Sidebar.** Pinned chats, projects, other Macs, and workspaces are not shown in agent mode.

## Known limits

- **One subject in two topics.** Folding does not join a new topic with one from before your last fresh start, so a subject you come back to gets a second topic.
- **Detail recall in very long conversations.** After hundreds of exchanges, the Orchestrator sometimes misses a detail that sits inside a folded topic. The detail is still there, and opening the topic shows it.
- **Mistakes can be folded in.** A wrong answer can end up in a topic's summary as a decision, and later answers may rely on it. Correct a mistake in the conversation when you see it.
- **Local models.** Agent mode has not been tested with a local model. There, folding shares the machine with the chat and may be slow.
- **Untrusted content.** Agent mode has not yet been tested against hostile input, such as a web page or file written to mislead an assistant. Read every approval card before applying it.
- **Provider outage in a long conversation.** If your provider is down and Osaurus falls back to a smaller model, a long conversation may not fit and the reply can fail.
- **Languages.** Search inside folded topics uses an English-language search model, so it may find less in other languages.

## Defaults

These values are starting points and may change during the beta.

| Setting | Default |
| --- | --- |
| History budget | Half the model's context window, up to 32,000 tokens |
| Folding prepares at | 70% of the budget |
| Folding applies at | 80% of the budget, or 60% while you are away |
| Away means | 5 minutes without input, and nothing running |
| Promoted tools | Up to 6, after 3 uses in 30 days |
| Notes file | Up to 2,000 characters |

## Feedback

Agent mode is a beta, and reports are welcome. Open an issue with what you asked, what happened, and the model you were using.
