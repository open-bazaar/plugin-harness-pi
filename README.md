# Bazaar Compute Pi Harness Plugin

Run your Bazaar Compute agents on the [Pi coding agent CLI](https://github.com/earendil-works/pi).

## Requirements

- Bazaar Compute (`bcn`)
- Pi CLI, installed and configured:

  ```sh
  npm install --global @earendil-works/pi-coding-agent
  pi --version
  ```

## Install

```sh
bcn plugin install open-bazaar/plugin-harness-pi
```

## Use

Create an agent that uses Pi:

```sh
bcn agent add --name assistant --channel telegram --harness pi
```

Optional settings:

| Option    | Description                                                                   |
| --------- | ----------------------------------------------------------------------------- |
| `model`   | Pi model to use (`provider/id` or model pattern). Defaults to Pi's default.   |
| `effort`  | Thinking level, such as `off`, `low`, `medium`, or `high`.                    |
| `api_key` | API key override for the configured model's provider.                         |

For example:

```sh
bcn agent edit assistant --set harness.model=<provider/model> --set harness.effort=medium
```

Run `bcn plugin show pi` to list every option.
