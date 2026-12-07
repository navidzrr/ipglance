# ipglance

ipglance shows where your public IP is from your macOS menu bar.

![ipglance](docs/screenshot.png)

## Features

- See a country flag and city in the menu bar, for example 🇺🇸 Ashburn.
- Open the dropdown to see your public IP and network organization, or click **Copy** to copy the IP.
- Refreshes when your network changes and every 5 minutes by default. Use **Check Every** to change the interval or choose **Only on network change**.

## Install

1. Download `ipglance.zip` from GitHub Releases and unzip it.
2. Move `ipglance.app` to `/Applications` and open it.
3. If macOS blocks it, go to **System Settings > Privacy & Security > Open Anyway**.

To launch ipglance when you sign in, enable **Open at Login** from its menu.

## Build from source

Requires macOS 13 or later and the Xcode Command Line Tools. Run `./build.sh`.

## Privacy

ipglance sends your public IP to ipinfo.io over HTTPS to look up your location. When a VPN is detected, a DNS test contacts bash.ws. ipglance stores no lookup data.

## License

MIT.
