#!/usr/bin/env bash
# apps/paseo-with-agents/entrypoint-seed.sh
#
# Seeds pre-installed Paseo plugins (baked under /etc/paseo-seed/.paseo) into an
# empty or uninitialized /home/paseo/.paseo volume mount on container boot
# without overwriting existing user data, credentials, or config keys.
set -euo pipefail

IMAGE_HOME="/home/paseo"
: "${HOME:=$IMAGE_HOME}"
: "${PASEO_HOME:=${HOME}/.paseo}"
SEED_DIR="/etc/paseo-seed/.paseo"

if [[ -d "${SEED_DIR}/plugins" && ! -d "${PASEO_HOME}/plugins" ]]; then
    mkdir -p "${PASEO_HOME}"
    cp -R --no-preserve=ownership "${SEED_DIR}/plugins" "${PASEO_HOME}/plugins"

    if [[ -f "${SEED_DIR}/config.json" ]]; then
        node -e '
            const fs = require("fs");
            const seedPath = process.argv[1];
            const targetPath = process.argv[2];
            const imagePaseoHome = process.argv[3];
            const actualPaseoHome = process.argv[4];

            const rewrite = (val) => {
                if (typeof val === "string" && imagePaseoHome !== actualPaseoHome && val.startsWith(imagePaseoHome + "/")) {
                    return actualPaseoHome + val.slice(imagePaseoHome.length);
                }
                return val;
            };

            const seed = JSON.parse(fs.readFileSync(seedPath, "utf8"));
            let target = {};
            if (fs.existsSync(targetPath)) {
                target = JSON.parse(fs.readFileSync(targetPath, "utf8"));
            }

            if (target.version === undefined && seed.version !== undefined) {
                target.version = seed.version;
            }
            if (target.pluginsEnabled === undefined && seed.pluginsEnabled !== undefined) {
                target.pluginsEnabled = seed.pluginsEnabled;
            }
            if (seed.plugins && typeof seed.plugins === "object") {
                if (!target.plugins || typeof target.plugins !== "object") {
                    target.plugins = {};
                }
                for (const [id, entry] of Object.entries(seed.plugins)) {
                    if (target.plugins[id] === undefined) {
                        const cloned = { ...entry };
                        if (cloned.path !== undefined) {
                            cloned.path = rewrite(cloned.path);
                        }
                        target.plugins[id] = cloned;
                    }
                }
            }

            fs.writeFileSync(targetPath, JSON.stringify(target, null, 2) + "\n", "utf8");
        ' "${SEED_DIR}/config.json" "${PASEO_HOME}/config.json" "${IMAGE_HOME}/.paseo" "${PASEO_HOME}"
    fi

    if [[ "$(id -u)" == "0" ]]; then
        chown -R paseo:paseo "${PASEO_HOME}/plugins"
        if [[ -f "${PASEO_HOME}/config.json" ]]; then
            chown paseo:paseo "${PASEO_HOME}/config.json"
        fi
    fi
fi

exec /usr/local/bin/paseo-docker-entrypoint "$@"
