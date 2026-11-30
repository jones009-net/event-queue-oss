# Planning requests

The planning list stores requests that have not yet been sent to the provider. Add a track to planning, reorder it by its handle or arrow actions, and submit each selected item explicitly. Rearranging this list does not send a track or control playback. The direct request action remains available separately.

Server-side IDs and expected revisions ensure a stale drag cannot move or submit another entry. Pending, confirmed and unknown deliveries remain distinct. An ambiguous provider result is not automatically retried. Planning is session-only and is cleared when the provider connection changes.

The included demo and official Spotify Web API use this planning list. The generic contract can disable it for an external occurrence-aware provider; this release does not include such a provider.
