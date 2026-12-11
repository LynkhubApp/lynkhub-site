# lynkhub.ru

Lynk Hub landing page. GitHub Pages serves the root of `main` at [lynkhub.ru](https://lynkhub.ru/).

## Head-unit screenshots

Use screenshots from the Lynk & Co 900 head unit that show features available in the public release. Save the original captures outside the site repository. Before publishing, remove account names, contacts, notifications, precise location, home and work addresses, VIN and other identifying details. Keep the original aspect ratio and use WebP for the site.

| File | Scene |
| --- | --- |
| `screenshots/driver-home.webp` | Driver's Flyme desktop with app shortcuts and Hub widgets. |
| `screenshots/driver-split.webp` | Driver's split screen with navigation and media side by side. Keep the map clear of personal destinations. |
| `screenshots/driver-floating.webp` | An open app beside a native Flyme floating window. Enable the Hub setting that moves the open app when this window appears. |
| `screenshots/passenger-home.webp` | Passenger's desktop with its shortcuts and widgets. |
| `screenshots/trip.webp` | Current trip with distance, moving time and speed. Use a summary without a route map. |

Find the matching `data-screenshot` in `index.html`. Set the hero image's `src` to the new file and update its intrinsic width, height and alt text. In a feature, replace `div.pending-shot` with an `img` with the listed path, actual width and height, descriptive Russian alt text, `loading="lazy"` and `decoding="async"`.
