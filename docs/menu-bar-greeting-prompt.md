# First-launch menu-bar greeting

Copy this prompt and replace the bracketed text.

> Add a one-time welcome bubble to the macOS menu-bar app [app name]. Show the exact text “[greeting]” in a small native popover pointing to the app’s existing menu-bar icon. On the first interactive launch, wait until the button is visible, then show the greeting after a short delay. Keep keyboard focus where it is. Use the system font, adaptive colors, and enough padding for the text and emoji.
>
> Clicking outside should dismiss the bubble. Clicking the icon should dismiss it and open the normal menu on that same click. If the user opens the menu during the initial delay, cancel the pending bubble. Save a per-user preference only after the greeting appears, so ordinary relaunches and updates do not repeat it. Defer it on login launches. Preserve the existing menu actions, shortcuts, and accessibility labels.
>
> Verify the fresh-launch and subsequent-launch paths using isolated preferences. Also test an early icon click, outside dismissal, and opening the normal menu while the bubble is visible.
