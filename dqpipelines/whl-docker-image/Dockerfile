ARG BASE_IMAGE
FROM ${BASE_IMAGE}

WORKDIR /app

# Build-time metadata labels
ARG APP_VERSION
ARG BASE_IMAGE_DIGEST="unknown"
ARG BUILD_TIMESTAMP="unknown"
ARG GIT_COMMIT="unknown"
# "--no-index" for new compiled bundles (fully offline); empty for old .whl releases
ARG PIP_OFFLINE=""

LABEL org.regulus.app.version="${APP_VERSION}" \
      org.regulus.base.image="${BASE_IMAGE}" \
      org.regulus.base.digest="${BASE_IMAGE_DIGEST}" \
      org.regulus.build.timestamp="${BUILD_TIMESTAMP}" \
      org.regulus.git.commit="${GIT_COMMIT}"

# Ensure Python & pip exist (if golden image already has them, this is a no-op)
RUN command -v python3 >/dev/null 2>&1 || \
    (apt-get update && apt-get install -y python3 python3-pip && rm -rf /var/lib/apt/lists/*)

# Install the app from the wheels downloaded on the agent.
#   New releases: app + all dependency wheels, installed offline (--no-index).
#   Old releases: single app wheel, dependencies come from PyPI.
COPY wheels/ /tmp/wheels/

RUN python3 -m pip install --no-cache-dir --break-system-packages --ignore-installed \
        ${PIP_OFFLINE} --find-links /tmp/wheels \
        "dq_app==${APP_VERSION}" "psycopg[binary]>=3.1" \
    && rm -rf /tmp/wheels

# Migration SQL files -> /app/migration, plus small launchers in /app.
# The app modules are compiled (no .py source), so /app/migration.py and
# /app/Userdetails.py are launchers that run the installed modules.
# Usage is unchanged:  python3 /app/migration.py [--migrations-dir migration]
RUN MIG_DIR=$(python3 -c "import importlib.util as u; s=u.find_spec('migration_scripts'); print(list(s.submodule_search_locations)[0] if s else '')") \
    && if [ -n "$MIG_DIR" ] && [ -d "$MIG_DIR" ]; then \
         mkdir -p /app/migration \
         && find "$MIG_DIR" -maxdepth 1 -type f -name "*.sql" -exec cp {} /app/migration/ \; \
         && echo "✅ $(ls /app/migration | wc -l) migration scripts copied from $MIG_DIR"; \
       else echo "⚠️ migration_scripts package not found"; fi \
    && printf '%s\n' \
         '"""Launcher: runs the installed (compiled) migration module."""' \
         'import sys' \
         'sys.path = [p for p in sys.path if p not in ("", "/app")]' \
         'from migration import main' \
         'main()' \
         > /app/migration.py \
    && printf '%s\n' \
         '"""Launcher: runs the installed (compiled) DQ.Userdetails module."""' \
         'import sys' \
         'sys.path = [p for p in sys.path if p not in ("", "/app")]' \
         'import DQ.Userdetails' \
         > /app/Userdetails.py \
    && (cd /tmp && python3 -c "import migration, DQ.main") \
    && echo "✅ dq_app ${APP_VERSION} installed and importable"

EXPOSE 8000

# Works for both compiled and old pure-Python wheels
# ("python3 -m DQ.main" cannot run a compiled module).
CMD ["python3", "-c", "from DQ.main import main; main()"]
