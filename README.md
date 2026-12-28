# Minecraft backup

Backs up your Minecraft worlds with git every time you close the game, and pushes them to a private GitHub repo if you want. For Windows.

## Set up

1. Install [Git for Windows](https://git-scm.com/download/win).
2. Copy `.env.example` to a new file named `.env`, and put your settings in it. The defaults suit Java Edition with the official launcher. Prism Launcher settings are in the file too.
3. Double-click `Install.cmd`. Run it again whenever you change `.env`.

From then on, closing Minecraft commits your saves to `saves.git` in this folder, with a message like `Backup 2026-12-25 22:41:07`. If nothing changed, no commit is made. `backup.log` shows what happened. `Uninstall.cmd` stops it and keeps your backups.

`.env`, `saves.git` and `backup.log` are private to you, and `.gitignore` keeps them out of git.

## See your backups

Open a terminal in this folder:

    git --git-dir=saves.git log --oneline

## Get a world back

This writes an old copy to a zip and doesn't touch your current saves. Replace `abc1234` with an id from the list above and `survival` with the world's folder name:

    git --git-dir=saves.git archive --format=zip -o survival-old.zip abc1234 survival

With Minecraft closed, unzip it into `%APPDATA%\.minecraft\saves`. Rename or move the current world folder first, so the two don't mix.

## Push to GitHub

Set `REMOTE_URL` in `.env` to a private, empty GitHub repository, then run `Install.cmd` again and sign in if asked. Every backup is then pushed to its `main` branch. If a push fails or is cut off (for example, you're offline or you close the laptop), the backup stays on this PC. The script tries again every minute while it's running, and checks that GitHub is up to date each time you sign in to Windows.

### If a push fails

The script keeps trying by itself, so you only need this if it keeps failing or you don't want to wait. Open a terminal in this folder and use the same repo link as in `.env`:

    git --git-dir=saves.git push https://github.com/your-name/minecraft-saves.git HEAD:refs/heads/main

Sign in if a window opens. `Everything up-to-date` means nothing was missing. Otherwise the error tells you what to fix:

- **Could not resolve host:** you're offline. Try again once you're connected.
- **Repository not found** or **Authentication failed:** check the link, and that you signed in to the GitHub account that owns the repo.
- **Rejected (fetch first)** or **(non-fast-forward):** the repo already has other commits in it, such as a README. Create a new empty repo and use its link.

GitHub refuses any file over 100 MB and any single push over 2 GB. If that happens, `backup.log` shows `PUSH ERROR`.

Without `REMOTE_URL`, backups are on this PC only, so they don't protect against losing the disk.
