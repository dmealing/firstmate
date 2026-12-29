# How this fork changes firstmate

This fork runs on more than one computer and follows upstream firstmate.
Every line it changes can conflict with the next upstream update and can change how another computer runs.
So local configuration comes first, and firstmate code changes are the last choice.

## Before changing firstmate

Take the first step that works.

1. **Use what exists.**
   A setting under `config/`, a dispatch rule, a brief, or a preference in `data/captain.md` or `data/captain-shared.md`.
2. **Add something local.**
   A personal skill, a hook in the harness settings, a registered `state/<id>.check.sh`, a small script outside this repository, or a trusted adapter under `config/extensions.d/`.
3. **Build it in the tool it belongs to.**
   Pages, questions, plans and Jira belong in Quarterdeck.
   Usage and cost belong in the spend tracker.
4. **Change firstmate.**
   Only for a firstmate bug that steps 1 to 3 cannot work around, or for a small general hook that lets the real behavior live in steps 1 to 3.

## When firstmate does change

- A new feature needs the captain's yes first.
  The question names what was tried in steps 1 to 3 and why it fell short.
- A new behavior is off unless a local setting turns it on.
  With the setting absent, every computer behaves as before.
- Prefer a new file and one call to it over edits spread through upstream files.
- No computer names, personal paths, account names, or employer facts in the repository.
- The pull request says what changes on a computer that does nothing.
- A fix that would help every firstmate user is marked "useful upstream".
  Sending it there still needs the captain's word.
- Do not add to a feature that is waiting to move out of firstmate, except to fix a bug.

## Quarterdeck and the spend tracker

These are shared tools, so changing their code is fine.
Each change works for every computer that runs them, and differences between computers are settings on each one.

They are meant to become open source tools with plugins:

- The core holds nothing specific to one person, computer or employer.
- Anything that differs goes in local settings first, and in a plugin when settings are not enough.
- General plugins can be separate repositories, public or private.
- Employer-specific plugins stay in that employer's repositories and are worked on under that employer's account.
- The plugin design needs the captain's approval before anyone builds it.
  Until then, keep new code easy to separate.
