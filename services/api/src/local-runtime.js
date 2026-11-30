import { createApp } from './app.js';
import { createSpotifyConnection } from './spotify-connection.js';
import { createPartyProtection } from './party-protection.js';
import { createPlayerProtection } from './player-protection.js';
import { createLanControl } from './lan-control.js';

/** Local runtime for demo mode and the official Spotify Web API. */
export function createLocalRuntime({ port = 8787, mode, webDirectory, ...options } = {}) {
  const connection = createSpotifyConnection({ port, mode });
  const protection = options.protection ?? createPlayerProtection({ party: createPartyProtection({ file: process.env.EVENT_Q_TEST_SESSION === '1' ? null : undefined }) });
  const appWithProtection = args => {
    const lanControl = options.lanControl ?? (process.env.EVENT_Q_TEST_SESSION === '1' ? null : createLanControl({ backendPort: port, webDirectory }));
    const app = createApp({ ...args, protection, lanControl });
    if (lanControl) app.once('listening', () => { void lanControl.startConfigured().catch(() => console.error('WLAN-Zugang nicht gestartet. Lokale Einrichtung unter /network prüfen.')); });
    const close = app.close.bind(app);
    let lanStopping;
    app.close = callback => {
      // Revoke immediately, then keep the normal close callback pending until
      // both listeners have stopped. Never report successful partial shutdown.
      if (!lanStopping) {
        try { lanStopping = Promise.resolve(lanControl?.close()).then(() => null, () => new Error('WLAN-Zugang konnte nicht vollständig beendet werden.')); }
        catch { lanStopping = Promise.resolve(new Error('WLAN-Zugang konnte nicht vollständig beendet werden.')); }
      }
      protection.close();
      close(backendError => { void lanStopping.then(lanError => {
        const cause = backendError ?? lanError;
        if (typeof callback === 'function') callback(cause);
        else if (cause) console.error('Event-Q konnte nicht vollständig beendet werden.');
      }); });
      return app;
    };
    return app;
  };
  return appWithProtection({ spotify: connection, webDirectory, ...options });
}
