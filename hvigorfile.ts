import fs from 'fs';
import path from 'path';
import { getNode } from '@ohos/hvigor';
import { appTasks, OhosAppContext, OhosPluginId } from '@ohos/hvigor-ohos-plugin';

/*
 * Signing material is injected from outside the repository.
 *
 * DevEco writes keystore paths and cleartext passwords straight into
 * build-profile.json5 when you generate a signature. Keeping that file free of
 * secrets means the signing config has to arrive some other way: point
 * PASEO_SIGNING_DIR at a directory holding signingConfigs.json and hvigor
 * splices it into the build profile at evaluation time.
 *
 * Without the variable the build still works and produces an unsigned HAP,
 * which is enough to check that everything compiles.
 */

const SIGNING_DIRECTORY_ENV = 'PASEO_SIGNING_DIR';
const SIGNING_CONFIG_FILE = 'signingConfigs.json';

interface SigningMaterial {
  storeFile: string;
  storePassword: string;
  keyAlias: string;
  keyPassword: string;
  signAlg: string;
  profile: string;
  certpath: string;
}

interface SigningConfig {
  [key: string]: unknown;
  name: string;
  type?: string;
  material: SigningMaterial;
}

function requireString(value: unknown, field: string): string {
  if (typeof value !== 'string' || value.length === 0) {
    throw new Error(`Signing field ${field} must be a non-empty string.`);
  }
  return value;
}

function requireReadableFile(filePath: string, field: string): void {
  if (!path.isAbsolute(filePath)) {
    throw new Error(`Signing material ${field} must be an absolute path.`);
  }
  try {
    const resolved = fs.realpathSync(filePath);
    fs.accessSync(resolved, fs.constants.R_OK);
    if (!fs.statSync(resolved).isFile()) {
      throw new Error('not a regular file');
    }
  } catch {
    throw new Error(`Signing material ${field} is missing or unreadable: ${filePath}`);
  }
}

function parseMaterial(value: unknown, configName: string): SigningMaterial {
  if (typeof value !== 'object' || value === null || Array.isArray(value)) {
    throw new Error(`Signing config ${configName} has no material object.`);
  }
  const input = value as Record<string, unknown>;
  const material: SigningMaterial = {
    storeFile: requireString(input.storeFile, `${configName}.storeFile`),
    storePassword: requireString(input.storePassword, `${configName}.storePassword`),
    keyAlias: requireString(input.keyAlias, `${configName}.keyAlias`),
    keyPassword: requireString(input.keyPassword, `${configName}.keyPassword`),
    signAlg: requireString(input.signAlg, `${configName}.signAlg`),
    profile: requireString(input.profile, `${configName}.profile`),
    certpath: requireString(input.certpath, `${configName}.certpath`),
  };
  requireReadableFile(material.storeFile, `${configName}.storeFile`);
  requireReadableFile(material.profile, `${configName}.profile`);
  requireReadableFile(material.certpath, `${configName}.certpath`);
  return material;
}

function loadSigningConfigs(): SigningConfig[] | undefined {
  const directory = process.env[SIGNING_DIRECTORY_ENV];
  if (!directory) {
    return undefined;
  }

  const configPath = path.join(path.resolve(directory), SIGNING_CONFIG_FILE);
  let raw: string;
  try {
    raw = fs.readFileSync(configPath, 'utf8');
  } catch {
    throw new Error(`${SIGNING_DIRECTORY_ENV} must contain a readable ${SIGNING_CONFIG_FILE}.`);
  }

  let parsed: unknown;
  try {
    parsed = JSON.parse(raw) as unknown;
  } catch {
    throw new Error(`${SIGNING_CONFIG_FILE} is not valid JSON.`);
  }
  if (!Array.isArray(parsed) || parsed.length === 0) {
    throw new Error(`${SIGNING_CONFIG_FILE} must be a non-empty array.`);
  }

  return parsed.map((entry): SigningConfig => {
    if (typeof entry !== 'object' || entry === null || Array.isArray(entry)) {
      throw new Error('Each signing config must be an object.');
    }
    const input = entry as Record<string, unknown>;
    const name = requireString(input.name, 'name');
    const config: SigningConfig = { name, material: parseMaterial(input.material, name) };
    if (input.type !== undefined) {
      config.type = requireString(input.type, `${name}.type`);
    }
    return config;
  });
}

const rootNode = getNode(__filename);
if (!rootNode) {
  throw new Error('Unable to access the root hvigor node.');
}

rootNode.afterNodeEvaluate((node) => {
  const signingConfigs = loadSigningConfigs();
  if (!signingConfigs) {
    return;
  }

  const context = node.getContext(OhosPluginId.OHOS_APP_PLUGIN) as OhosAppContext | undefined;
  if (!context) {
    throw new Error('Unable to access the HarmonyOS app build context.');
  }

  const profile = context.getBuildProfileOpt();
  const products = profile.app.products;
  if (!Array.isArray(products)) {
    throw new Error('build-profile.json5 must define app products.');
  }

  const names = new Set(signingConfigs.map((config) => config.name));
  for (const product of products) {
    if (names.has(product.name)) {
      product.signingConfig = product.name;
    }
  }

  profile.app.signingConfigs = signingConfigs;
  context.setBuildProfileOpt(profile);
  console.log(`> hvigor Injected signing configuration from ${SIGNING_DIRECTORY_ENV}.`);
});

export default {
  system: appTasks,
  plugins: [],
};
