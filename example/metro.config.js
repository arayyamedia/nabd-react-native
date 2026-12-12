const path = require('path');
const { getDefaultConfig, mergeConfig } = require('@react-native/metro-config');

// The library is this repository's root (installed as a link): read its code, but take react and react-native from
// this app only, never from the library's own node_modules.
const root = path.resolve(__dirname, '..');
const escape = (p) => p.replace(/[/\\^$*+?.()|[\]{}]/g, '\\$&');

const config = {
  watchFolders: [root],
  resolver: {
    nodeModulesPaths: [path.resolve(__dirname, 'node_modules')],
    blockList: [new RegExp(`^${escape(path.join(root, 'node_modules'))}/.*$`)],
  },
};

module.exports = mergeConfig(getDefaultConfig(__dirname), config);
