#!/usr/bin/env bash
# ==============================================================================
# Единый скрипт публикации в репозиторий SergeyVKolmogorov/RobotMotorsControl
# Удаляет устаревшие файлы (drone_ctrl_10v8.sh, msp_bridge.py, gitignore),
# создает актуальный .gitignore, проверяет наличие новых файлов,
# выставляет права исполнения, создает коммит и отправляет изменения в main.
#
# Использование:
#   ./publish_repo-v2.sh [путь_к_клону_репозитория] [папка_с_новыми_файлами]
#
# Переменные окружения (необязательно):
#   GIT_USER_NAME="Sergey V. Kolmogorov"
#   GIT_USER_EMAIL="you@example.com"
#   DO_PUSH=0   # если 0 — только локальный коммит без git push
# ==============================================================================

set -euo pipefail

REPO_URL="https://github.com/SergeyVKolmogorov/RobotMotorsControl.git"
REPO_DIR="${1:-$PWD}"
SRC_DIR="${2:-}"
GIT_USER_NAME="${GIT_USER_NAME:-Sergey V. Kolmogorov}"
GIT_USER_EMAIL="${GIT_USER_EMAIL:-}"
DO_PUSH="${DO_PUSH:-1}"
COMMIT_MSG="Replace v10 scripts with drone_ctl_11-v4.sh and usb_bridge.py"

if ! command -v git >/dev/null 2>&1; then
    echo "[ОШИБКА] Не установлена утилита git." >&2
    exit 1
fi

if [ ! -d "$REPO_DIR/.git" ]; then
    echo "[INFO] Клонирование $REPO_URL -> $REPO_DIR"
    git clone "$REPO_URL" "$REPO_DIR"
fi

if [ -n "$SRC_DIR" ]; then
    if [ ! -d "$SRC_DIR" ]; then
        echo "[ОШИБКА] Папка с новыми файлами не найдена: $SRC_DIR" >&2
        exit 1
    fi
    for f in drone_ctl_11-v4.sh usb_bridge.py start_drone.sh test_drone_linux20-v3.sh README.md requirements.txt; do
        if [ -f "$SRC_DIR/$f" ]; then
            cp -f "$SRC_DIR/$f" "$REPO_DIR/$f"
            echo "[OK] Скопирован файл: $f"
        fi
    done
fi

cd "$REPO_DIR"

git config user.name "$GIT_USER_NAME"
if [ -n "$GIT_USER_EMAIL" ]; then
    git config user.email "$GIT_USER_EMAIL"
elif [ -z "$(git config user.email || true)" ]; then
    git config user.email "SergeyVKolmogorov@users.noreply.github.com"
fi

if git show-ref --verify --quiet refs/heads/main; then
    git checkout main
else
    git checkout -B main
fi

for old_file in drone_ctrl_10v8.sh msp_bridge.py gitignore; do
    if git ls-files --error-unmatch "$old_file" >/dev/null 2>&1; then
        git rm -f "$old_file"
        echo "[OK] Удален из git: $old_file"
    elif [ -e "$old_file" ]; then
        rm -f "$old_file"
        echo "[OK] Удален с диска: $old_file"
    fi
done

cat << 'EOF' > .gitignore
BlackBox.log
BlackBox*.csv
drone_telem.dat
drone_telem.dat.tmp
__pycache__/
*.py[cod]
.DS_Store
EOF
echo "[OK] Создан .gitignore"

REQUIRED_FILES=(
    drone_ctl_11-v4.sh
    usb_bridge.py
    start_drone.sh
    test_drone_linux20-v3.sh
    README.md
    requirements.txt
)
MISSING=0
for req in "${REQUIRED_FILES[@]}"; do
    if [ ! -f "$req" ]; then
        echo "[ПРЕДУПРЕЖДЕНИЕ] В $REPO_DIR отсутствует файл: $req" >&2
        MISSING=1
    fi
done
if [ "$MISSING" -eq 1 ]; then
    echo "[ОШИБКА] Поместите перечисленные файлы в $REPO_DIR (или передайте путь к ним вторым аргументом) и повторите запуск." >&2
    exit 1
fi

chmod +x drone_ctl_11-v4.sh usb_bridge.py start_drone.sh test_drone_linux20-v3.sh

if [ -x "./test_drone_linux20-v3.sh" ]; then
    ./test_drone_linux20-v3.sh
fi

git add -A

if git diff --cached --quiet; then
    echo "[INFO] Изменений для коммита нет."
    exit 0
fi

git commit -m "$COMMIT_MSG"
echo "[OK] Создан коммит в ветке main: $COMMIT_MSG"

if [ "$DO_PUSH" = "1" ]; then
    git push -u origin main
    echo "[OK] Изменения отправлены в origin/main"
else
    echo "[INFO] DO_PUSH=0 — отправка на GitHub пропущена."
fi
