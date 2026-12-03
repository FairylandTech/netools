# 部署（deploy/）

`deploy/` 是使用已发布镜像的部署模板，`deploy/deploy.sh` 负责把模板装进一个**部署工作目录**并启动服务。源码构建部署见根目录 `compose.yaml` 与 `scripts/run-local.sh`，不在本文范围。

## 文件

| 文件 | 作用 |
| --- | --- |
| `deploy/compose.yaml` | API + Redis。所有可调参数以 `${VAR:-默认值}` 引用 |
| `deploy/.env.example` | 与 `compose.yaml` 的变量**一一对应**，顺序、默认值相同 |
| `deploy/config/*.example.json` | 凭证格式示例 |
| `deploy/deploy.sh` | 自动部署脚本 |

对齐规则：在 `compose.yaml` 新增 `${VAR:-x}` 时，同时在 `.env.example` 写 `VAR=x`；反之亦然。可用下面两条命令核对（无输出即一致）：

```bash
diff <(grep -o '\${[A-Z_]*' deploy/compose.yaml | tr -d '${' | sort -u) <(grep -oE '^[A-Z_]+=' deploy/.env.example | tr -d = | sort -u)
diff <(grep -oE '\$\{[A-Z_]+:-[^}]*\}' deploy/compose.yaml | sed -E 's/\$\{([A-Z_]+):-(.*)\}/\1=\2/' | sort -u) <(grep -E '^[A-Z_]+=.' deploy/.env.example | sort -u)
```

## 工作目录

工作目录保存部署拥有的一切：

```text
<工作目录>/
├── compose.yaml          # 由 deploy.sh 从模板同步，改动前的旧版本备份为 compose.yaml.bak.<时间>
├── deploy.sh             # 脚本副本，之后可在工作目录内直接重跑
├── .env / .env.example
├── config/               # 700
│   ├── scamalytics-keys.json   # 644，容器 UID 10001 读取
│   └── ipregistry-keys.json    # 644，[] 表示不启用
└── data/redis/           # Redis AOF（bind mount 到容器 /data）
```

工作目录按优先级取：`--dir DIR` → 环境变量 `NETOOLS_HOME` → `$HOME/netools`。

Redis 数据目录由 `.env` 的 `REDIS_DATA_DIR` 决定，默认 `./data/redis`；相对路径以工作目录（`compose.yaml` 所在目录）为基准，也可写绝对路径。直接在仓库 `deploy/` 下运行 compose 时数据落在 `deploy/data/`，已加入 `.gitignore`。

## deploy.sh

```bash
bash deploy/deploy.sh --dir /opt/netools
bash deploy/deploy.sh --dir /opt/netools --image fairylandfuture/netools:0.3.0
bash /opt/netools/deploy.sh --dir /opt/netools --no-pull   # 本机构建的镜像标签
```

执行步骤：

1. 检查 `docker`、Compose v2 和 daemon 可达。
2. 同步模板到工作目录（脚本所在目录即工作目录时跳过）。
3. `.env`：不存在则从模板复制；已存在则只**追加**模板中缺失的键，不改已有值。`--image` 写入 `NETOOLS_IMAGE`。`SERVICE_API_TOKEN` 为空时生成 64 位十六进制令牌（不打印到终端）。权限 600。
4. 凭证：`scamalytics-keys.json` 不存在时从示例复制；`ipregistry-keys.json` 不存在时写 `[]`。任一文件与示例完全相同（仍是占位凭证）时，脚本以退出码 3 停止，提示填写后重跑。
5. 创建 Redis 数据目录。若存在旧模板的命名卷 `<项目名>_redis-data`（项目名默认 `netools-deploy`）且新目录为空，先 `compose stop`，再用 `redis:7.4-alpine` 把卷内容 `cp -a` 进新目录；旧卷保留，确认无误后手动 `docker volume rm`。
6. `compose config --quiet` → `pull`（`--no-pull` 跳过）→ `up -d --remove-orphans --wait`；失败时输出 `ps` 与 API 最近 50 行日志后退出。
7. 有 `curl` 时请求 `http://<API_BIND_HOST>:<API_PORT>/readyz`（`0.0.0.0` 按 `127.0.0.1` 探测）。

重复执行是幂等的：保留 `.env`、凭证和 Redis 数据，只做拉取与重建。升级镜像即 `--image <新版本>` 重跑。

退出码：`0` 成功；`1` 环境或启动失败；`2` 参数错误；`3` 需要先填写凭证。

## 注意

- 不要对部署执行 `docker compose down -v` 或删除 `data/redis`：其中是额度账本（Scamalytics 月度余额、ipregistry 长期余额、预检计数）。
- 迁移只在新目录为空时进行；新目录已有数据时脚本只警告，不覆盖。
- 脚本不读取或输出凭证内容，日志中只有文件路径。
