{{flutter_js}}
{{flutter_build_config}}

_flutter.loader.load({
  onEntrypointLoaded: async function(engineInitializer) {
    try {
      const appRunner = await engineInitializer.initializeEngine();
      await appRunner.runApp();
      document.getElementById('boot-status')?.remove();
    } catch (error) {
      const status = document.querySelector('#boot-status span');
      if (status) status.textContent = 'Die App konnte nicht geladen werden. Bitte Seite neu laden.';
      console.error('Event-Q konnte nicht geladen werden.', error);
    }
  }
});
