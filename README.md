# BreinDPI

Неофициальная модифицированная сборка NetFix с пользовательской версией Zapret 2.0.0.

## Подготовка первого исходного снимка

1. Добавьте архив `zapret-breindpi-2.0.0.zip` в папку `build-config/` этого репозитория.
2. После загрузки GitHub Actions автоматически запустит **Bootstrap BreinDPI**.
3. Workflow импортирует зафиксированный исходный снимок NetFix, применит изменения BreinDPI и опубликует полный исходный код в `main`.
4. Workflow **Build BreinDPI** соберёт Windows x64 установщик, portable ZIP и архив исходников.

Исходники NetFix: https://github.com/rupleide/NetFix

Условия и уведомления производной сборки находятся в `build-config/UPSTREAM-TERMS.md`.
