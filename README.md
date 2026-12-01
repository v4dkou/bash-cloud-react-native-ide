# bash-cloud-react-native-ide

A small cloud IDE for React Native in one Bash script. It starts a Linux sandbox with your checkout and Metro, an iOS simulator and an Android emulator on [run.cloud](https://run.cloud), and optionally code-server with both device screens in a tab.

Works from macOS, Linux and WSL.

```bash
curl -fsSL https://raw.githubusercontent.com/v4dkou/bash-cloud-react-native-ide/main/install.sh | bash
cloud-ide up both --editor
```

Stop it with Ctrl-C, or from a second terminal:

```bash
cloud-ide down
```

Other ways to start it:

```bash
cloud-ide up ios            # one device, edit cloud-counter/App.js locally
cloud-ide up android --editor
PROJECT_REPO=https://github.com/OWNER/REPO.git PROJECT_REF=your-commit-sha cloud-ide up both --editor
```

The installer puts `cloud-ide` in `~/.local/bin`, adds the run.cloud CLI and jq if they are missing, asks you to sign in, and then offers to start the workspace right away. Answer `n` to start it later with the command above. Add `~/.local/bin` to your `PATH` if it is not there.

## Disclaimer

I work on run.cloud, and this script uses run.cloud for the sandbox, the iOS simulator and the Android emulator. Nothing else in it depends on us. You are welcome to swap the sandbox or the simulator stack for one of our competitors: the calls to change are the `runcloud sandbox`, `runcloud ios` and `runcloud android` commands in `cloud-ide.sh`.

How it works: [A cloud IDE for React Native](https://run.cloud/react-native-cloud-dev-environment/).

## Files

- `install.sh`: downloads `cloud-ide.sh` and runs its `install` step.
- `cloud-ide.sh`: the whole launcher.
- `react-native-cloud-project.tgz`: the sample Expo app and the simulator preview extension, checked against a SHA-256 pinned in the launcher.
