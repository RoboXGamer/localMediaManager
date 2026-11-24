export default {
  app: {
    name: "Local Media Manager",
    identifier: "app.localmediamanager.desktop",
    version: "0.3.0",
  },
  build: {
    mainProcess: "zig",
    zig: { version: "0.17.0" },
    copy: { dist: "views/main" },
    win: { bundleCEF: false, bundleWGPU: false },
  },
};
