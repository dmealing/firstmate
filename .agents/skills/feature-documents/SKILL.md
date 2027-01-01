---
name: feature-documents
description: >-
  Load before planning a feature, or writing or changing one of its documents, in a project whose work-axi settings ask for documents or sizes; when a start or a merge is refused for a missing document or size; and for the weekly look at what was decided without the captain.
user-invocable: false
metadata:
  internal: true
---

# Documents of a feature

A feature can need up to five documents before it is built and merged: UI design, architecture, test plan, security review and devops plan.
The owner, called the captain in Quarterdeck, says yes to them.
Bug fixes, chores, operations, research and design tasks need none.

`work-axi document list <item>` says which ones a feature or an epic needs, what each must be ready for, and where it stands.
When it asks for none, go on without them.

## Write them

Do this while you plan, when you still have the research at hand.
Planning is a task of its own, with the type `design` or `research`: a feature task without its documents does not start.

1. **Decide which of the five apply.** The top of each form says when.
   For each that does not apply, record one line with the fact that makes it so: `work-axi document skip <item> <kind> --reason "<the fact>"`.
   "Not needed" is not a reason.
   "No screen changes" is.
2. **Look first** for an approved page that already covers it.
   The pages of an epic count for all its feature tickets.
3. **Write each missing page from its form.** Load only the forms you need:
   [UI design](forms/ui-design.html), [architecture](forms/architecture.html), [test plan](forms/test-plan.html), [security review](forms/security-review.html), [devops plan](forms/devops-plan.html).
   Copy the form, and give the copy its own title in place of the word "Form" and the name of the kind.
4. Start with what the owner says yes to: 3 to 5 lines that they could say no to.
   Name what it costs and what stays open.
5. Use names, numbers and files from this project, and say where a number comes from.
   If you guess, write "a guess".
6. Draw screens and parts.
   Do not describe what you can draw.
7. Leave out everything that would be true for any project.
8. Make it one web page that reads well on a phone, without scripts.
   Put drawings inside it, and pictures in files beside it.
9. **Ask another agent to write the security review.** Give it the ticket and the other pages.
10. **Give each page to a second reader** (below).
    Answer each of its questions in the page, once.
    What is still open then goes into the blue box “What you say yes to”, and the owner decides.

No script counts headings or words.
A page can have every heading and still say nothing.

## The second reader

Another agent gets one page, nothing else, and these words:

> You get one design page and nothing else.
> Imagine that you must build from it now.
> List each thing you would have to guess, each place where two lines disagree, and each line that would be true for any project.
> Do not judge the style.
> Do not suggest features.
> If you have to guess nothing, say so.

## Ask once

Save each page, then ask for everything the start needs on one card:

```sh
work-axi document add guests-pay ui-design docs/ui-design.html --summary "Guests pay on one page"
work-axi document add guests-pay architecture docs/architecture.html --summary "One table for payments"
work-axi document add guests-pay test-plan docs/test-plan.html --no-yes "Every rule has a test"
work-axi document skip guests-pay security-review --reason "No new way in, data, right, secret or outside package"
work-axi document ask guests-pay
```

Say with `--open "<what is open>"` or `--no-yes "<why nothing is open>"` whether a page needs a yes when its rule asks only for open points.
The devops plan goes on the same card if it is ready, and else comes later, before the merge.
Until the answer comes, start something else.
Never answer such a card yourself, and never record a yes that the owner did not give.

## Build from them

Build from the saved copies that `work-axi document list <item>` names.

If building shows that a page is wrong, change the page first, then the code.
Save it with `--changed "<what>"` and `--why "<why>"`, each in one line, and ask again: a yes belongs to one exact version.
Never change an expected result to make a test pass.

When a start or a merge is refused, the message names the document that is missing and the next command.
Get that document and its yes.
Do not change the type, the epic or the stage of the work to get past the check.

## Sizes

In a project that checks sizes, no task starts without one, whatever its type: give `--size-hours <n>` when you add the task.
The number is agent hours with tests and review.
When an epic comes to more than 8 hours together, ask the owner before you start it: now, later or drop.
After their now, `work-axi size-yes <epic> --hours <n> --from <question-key>` records it.
Never make a size smaller, or split an epic, to stay under the limit.

## In Firstmate

The owner is the captain.
The crewmate who plans the feature writes the pages and adds them; the security review and the second reading go to other agents.
A crewmate in another project does not see this skill, so give the planning brief the absolute path of this file.

Turn documents or sizes on for a project only on the captain's word; `work-axi project set --help` owns the settings.

Record each choice that you make yourself, and that the captain could have made, as a table row in `data/decisions.md`.
Once a week run `bin/fm-weekly-choices.sh` and put what it prints on one card; its header owns the form of the row.
