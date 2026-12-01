# 从 upstream 同步代码到 main 并合并到 dev

本文档描述如何将官方仓库（upstream）的代码同步到本 fork 的 `main` 分支，再同步到开发分支 `dev`。

## 远程仓库约定

| 名称 | URL | 说明 |
|------|-----|------|
| `origin` | `git@github.com:forestwanglin/medplum.git` | 本 fork |
| `upstream` | `https://github.com/medplum/medplum.git` | 官方仓库 |

## 第 1 步：拉取 upstream 最新代码

```bash
git fetch upstream
```

## 第 2 步：同步 main 分支

```bash
git checkout main
git merge upstream/main        # 或使用 git rebase upstream/main（如需线性历史）
git push origin main
```

- 如果 `main` 有本地提交，建议先 `git pull --rebase origin main` 确保基于最新 `origin/main`。
- 合并冲突时逐个解决，解决后 `git add` + `git commit`（或 `git rebase --continue`）。

## 第 3 步：同步到 dev 分支

```bash
git checkout dev
git merge main                # 将 main 合并进 dev
git push origin dev
```

如需线性历史，可改用 `git rebase main`。

## 常见问题

- **冲突**：`main` 与 `upstream/main` 冲突时，优先保留官方代码的正确性，本地改动需手动合并。
- **dev 落后 main**：`git checkout dev && git merge main` 即可，无需重新 rebase。
- **验证**：`git log --oneline -5` 与 `git status` 确认同步结果。
