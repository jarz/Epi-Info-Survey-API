# Epi Info Survey API

See the [workspace build instructions](https://github.com/jarz/Epi-Info-Workspace/blob/main/BUILDING.md) for Windows prerequisites and local validation commands.

The fork's [synthetic web workflow](.github/workflows/synthetic-web.yml) runs on pushes, pull requests and manual dispatch. It uses pinned workspace and database revisions to build and exercise unit, LocalDB, HTTPS/OAuth and browser checks on a disposable Windows runner. It does not deploy or validate production hosting.
