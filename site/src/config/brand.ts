export const BRAND = {
  name: "Brood Agent",
  shortName: "Brood",
  cli: "brood",
  installCmd: "curl -fsSL https://broodagent.com/install.sh | sh",
  nightlyCmd: "BROOD_CHANNEL=nightly curl -fsSL https://broodagent.com/install.sh | sh",
  githubUrl: "https://github.com/dextermiguel/brood",
  domain: "broodagent.com",
  tagline: "An Elixir code-mode harness for coding agents.",
} as const;
