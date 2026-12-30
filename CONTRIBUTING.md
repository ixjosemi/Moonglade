# Contributing

Thanks for helping improve Moonglade.

## Development setup

Requirements:

- macOS 14 or newer;
- Swift 6.0 or newer;
- Node.js 20 or newer for the OpenCode and Pi integration tests;
- for manual focus testing, Ghostty 1.3+, cmux, iTerm2, or Terminal, which select the exact
  tab, and any other app, such as Mirador or an editor, which is only brought forward. Ghostty
  and cmux both need AppleScript enabled.

```bash
git clone https://github.com/ixjosemi/Moonglade.git
cd Moonglade
swift build
swift run moonglade-tests
node Tests/OpenCodePlugin/moonglade_test.mjs
./scripts/build-app.sh
open .build/Moonglade.app
```

`swift build` does not compile Metal. If you edit `Sources/MoongladeApp/Ripple.metal`, regenerate the prebuilt shader library with `./scripts/compile-shaders.sh` and commit it with your change.

## Workflow

1. Open an issue for significant behavioral or architectural changes.
2. Add a failing behavioral test.
3. Implement the smallest complete change.
4. Run the full build and test commands.
5. Update documentation when behavior, permissions, privacy, or integrations change.
6. Get the change reviewed and scored as described in [Review before merge](#review-before-merge).

Use Conventional Commits, for example `fix(installer): reject symlinked config paths`, and [sign every commit](#signed-commits). Keep pull requests focused and explain security/privacy implications.

## Signed commits

Every commit in a pull request must show as **Verified** on GitHub. `main` accepts nothing else, the maintainer's own commits included: a single unverified commit on the branch blocks the merge, even when the pull request is squashed.

If you do not sign commits yet, an SSH key is the quickest way (`ssh-keygen -t ed25519` creates one if you have none):

1. [Add the public key to GitHub](https://docs.github.com/en/authentication/connecting-to-github-with-ssh/adding-a-new-ssh-key-to-your-github-account) as a **Signing Key**. A key added only for authentication does not count.
2. Tell Git to sign with it, using the path of your own public key, and commit with an email address verified on your GitHub account:

```bash
git config --global gpg.format ssh
git config --global user.signingkey ~/.ssh/id_ed25519.pub
git config --global commit.gpgsign true
```

If your commits are already signed and GitHub shows them as **Unverified** because it does not know the key, adding the key is enough. If they are unsigned, sign them again on top of the current `main` and update the pull request:

```bash
git fetch https://github.com/ixjosemi/Moonglade.git main
git rebase --exec 'git commit --amend --no-edit -S' FETCH_HEAD
git push --force-with-lease
```

The rebase drops merge commits, so a conflict you resolved in one may come up again.

GitHub's guide to [commit signature verification](https://docs.github.com/en/authentication/managing-commit-signature-verification/about-commit-signature-verification) covers GPG and S/MIME keys.

## Review before merge

Every pull request gets an adversarial review and a score before it merges, the maintainer's own and agent-written ones included. Both are written by a reviewer who did not write the change, and both are recorded in the pull request or linked from it. A review by an AI agent working in a fresh context, with no access to the author's session, counts. If you cannot arrange one, leave the Review boxes in the pull request template unticked and the maintainer provides the review before merging.

The review tries to break the change rather than read it. Run `swift build`, `swift run moonglade-tests`, `node Tests/OpenCodePlugin/moonglade_test.mjs` and `./scripts/build-app.sh` on the pull request's head; when the change adds tests, revert the implementation, keep the new tests, and confirm they fail; probe the edge cases the change claims to handle.

The score grades the change against its contract: the linked issue, or the pull request description when there is none. Each dimension is scored from 0 to 100 with the evidence behind it, where 100 means nothing a maintainer would ask to change and 90 means ready to merge as it is. Report the weighted total alongside the table; it informs the decision, and the findings below gate it. When a change has no runtime behaviour to test, such as documentation, score Tests on the checks that do apply.

| Dimension | Weight | Graded on |
| --- | ---: | --- |
| Acceptance | 30% | Every promise in the contract is implemented, edge cases included. |
| Tests | 20% | Each promise has a test that fails if the change is reverted, and the suite is green. |
| Security | 15% | Nothing exploitable, no data exposure, untrusted input validated. |
| Maintainability | 15% | Follows the closest existing code; no unneeded abstraction. |
| Operational | 10% | Builds, checks and failure paths are sound. |
| Scope | 10% | Only the agreed change. |

Findings carry a severity:

- **critical**: fails the contract, is exploitable, loses data, or breaks the build or the main tests;
- **major**: breaks an edge case or a secondary path, leaves a central promise without a protecting test, or breaks a pattern the repository already follows;
- **minor**: style, consistency or an optional improvement.

Critical and major findings are important: each one is fixed, or answered in the pull request with a reason, before merging.

## Pull requests

Pull requests must not contain credentials, personal session data, generated `.app` bundles, signing material, or unrelated formatting churn. By contributing, you agree that your contribution is licensed under the MIT License.
