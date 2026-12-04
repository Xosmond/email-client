<!-- Título: Conventional Commits, p. ej. "feat(app): búsqueda en el servidor" o "fix(relay): reconexión tras BYE". -->

## Qué cambia

## Cómo se probó

- [ ] `cargo test -- --include-ignored` (relay)
- [ ] `swift test` (GatoKit); con `GATO_IMAP_IT=1` si toca IMAP/SMTP
- [ ] App en el simulador o en el dispositivo
- [ ] Si cambia una funcionalidad: lista del README actualizada y `python3 scripts/repo_status.py features --write`

## Notas
