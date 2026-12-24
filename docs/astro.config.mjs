// @ts-check
import { defineConfig } from "astro/config";
import { unified } from "@astrojs/markdown-remark";
import starlight from "@astrojs/starlight";
import { remarkMermaid } from "./src/plugins/remark-mermaid.mjs";

// The canonical public URL. Override with SITE_URL at build time (Cloudflare
// Pages preview deployments get a per-branch hostname).
const site = process.env.SITE_URL || "https://docs.zimmer.tadasant.com";

export default defineConfig({
  site,
  // Astro defaults to attribute selectors, which outrank `:where()`. Our component
  // styles and src/styles/custom.css are written against the lower specificity.
  scopedStyleStrategy: "where",
  // Pages that were removed or merged into another, so old links still land.
  redirects: {
    "/sessions/user-view/": "/sessions/board-v2/",
  },
  markdown: {
    // Runs before Expressive Code, so ```mermaid fences are swapped for a raw
    // HTML node and never reach the syntax highlighter.
    // The plugin is a remark one, so this names the `unified` processor in place of
    // Astro's default (Sätteri), which does not run remark plugins.
    processor: unified({ remarkPlugins: [remarkMermaid] }),
  },
  integrations: [
    starlight({
      title: "Zimmer",
      description:
        "Self-hostable orchestration for AI coding agents. Sessions as isolated clones, a lifecycle you can reason about, and a catalog that wires the agent's context.",
      logo: {
        light: "./src/assets/logo-light.svg",
        dark: "./src/assets/logo-dark.svg",
        replacesTitle: false,
      },
      // Raster, not vector: the mark is a 3D render, and tracing it to SVG
      // produces a smear. The .ico holds the 16/32/48 renders; Head.astro adds
      // the PNG and apple-touch variants alongside it.
      favicon: "/favicon.ico",
      social: [
        {
          icon: "github",
          label: "GitHub",
          href: "https://github.com/tadasant/zimmer",
        },
      ],
      editLink: {
        baseUrl: "https://github.com/tadasant/zimmer/edit/main/docs/",
      },
      lastUpdated: true,
      customCss: [
        // Self-hosted variable fonts (bundled + hashed by Astro — no external
        // requests, works offline, CI-safe). Order matters: fonts before theme.
        "@fontsource-variable/ibm-plex-sans/wght.css",
        "@fontsource-variable/ibm-plex-sans/wght-italic.css",
        "@fontsource-variable/jetbrains-mono/wght.css",
        "./src/styles/custom.css",
      ],
      components: {
        // Injects the client-side Mermaid renderer on every page.
        Head: "./src/components/Head.astro",
        // Adds a page-level "Copy as Markdown" control beside every page title.
        PageTitle: "./src/components/PageTitle.astro",
      },
      sidebar: [
        {
          label: "Introduction",
          items: [
            { label: "What Zimmer is", slug: "intro/what-zimmer-is" },
            { label: "Philosophy", slug: "intro/philosophy" },
            { label: "Architecture", slug: "intro/architecture" },
            { label: "Core concepts", slug: "intro/concepts" },
          ],
        },
        {
          label: "Getting started",
          items: [
            { label: "Run it locally", slug: "start/local" },
            { label: "Run it in containers", slug: "start/containers" },
            { label: "Your first session", slug: "start/first-session" },
            { label: "Configuration reference", slug: "start/configuration" },
          ],
        },
        {
          label: "Sessions",
          items: [
            { label: "Your board", slug: "sessions/board-v2" },
            { label: "The session lifecycle", slug: "sessions/lifecycle" },
            { label: "Spawning and monitoring", slug: "sessions/spawning" },
            { label: "Runtimes", slug: "sessions/runtimes" },
            { label: "Goals and stop conditions", slug: "sessions/goals" },
            { label: "Transcripts", slug: "sessions/transcripts" },
            { label: "Session notes", slug: "sessions/notes" },
            { label: "Prompt attachments", slug: "sessions/prompt-attachments" },
            { label: "Outcome analysis", slug: "sessions/outcomes" },
            { label: "Triggers and schedules", slug: "sessions/triggers" },
            { label: "The Slack fast route", slug: "sessions/slack-fast-route" },
            { label: "Decision models", slug: "sessions/decision-models" },
            { label: "MCP Events spec pin", slug: "sessions/mcp-events-spec-pin" },
            { label: "Workflows", slug: "sessions/workflows" },
            { label: "Script triggers", slug: "sessions/script-triggers" },
            { label: "Root data", slug: "sessions/root-data" },
            { label: "Elicitation", slug: "sessions/elicitation" },
            { label: "Live Mode", slug: "sessions/live" },
            { label: "Hierarchy and human messages", slug: "sessions/hierarchy-and-human-messages" },
            { label: "Turn sources", slug: "sessions/turn-sources" },
            { label: "The Status summary", slug: "sessions/status-summary" },
            { label: "Spot and priority", slug: "sessions/spot-and-priority" },
            { label: "Board visibility", slug: "sessions/board-visibility" },
            { label: "CarPlay fit", slug: "sessions/carplay-fit" },
            { label: "Booting the app inside a session", slug: "sessions/dev-server" },
            { label: "Running tests inside a session", slug: "sessions/running-tests" },
          ],
        },
        {
          label: "Agent context (AIR)",
          items: [
            { label: "AIR: the mental model", slug: "air/overview" },
            { label: "How Zimmer consumes AIR", slug: "air/zimmer-integration" },
            { label: "Agent roots", slug: "air/agent-roots" },
            { label: "Skills, plugins, hooks, references", slug: "air/artifacts" },
            { label: "MCP servers", slug: "air/mcp-servers" },
          ],
        },
        {
          label: "Auth",
          items: [
            { label: "Auth architecture", slug: "auth/overview" },
            { label: "Web sign-in", slug: "auth/web-sign-in" },
            { label: "Agent harness credentials", slug: "auth/harness" },
            { label: "MCP server OAuth", slug: "auth/mcp-oauth" },
            { label: "Session token broker", slug: "auth/token-broker" },
            { label: "Connecting to /mcp over OAuth", slug: "auth/mcp-authorization-server" },
            { label: "Merge approvals across deployments", slug: "auth/merge-attestations" },
          ],
        },
        {
          label: "Extending Zimmer",
          items: [
            { label: "The REST API", slug: "extend/rest-api" },
            { label: "Zimmer's MCP server", slug: "extend/mcp-server" },
            { label: "MCP Apps (ui:// fragments)", slug: "extend/mcp-apps" },
            { label: "Adding an agent harness", slug: "extend/agent-harness" },
            { label: "Extensions", slug: "extend/extensions" },
            { label: "Transcript hooks", slug: "extend/transcript-hooks" },
            { label: "The browser extension", slug: "extend/browser-extension" },
            { label: "The iOS app", slug: "extend/ios-app" },
            { label: "Asking Zimmer from a native app", slug: "extend/native-app-quick-router" },
            { label: "Zimmer plugins", slug: "extend/zimmer-plugins" },
          ],
        },
        {
          label: "Operating Zimmer",
          items: [
            { label: "Self-hosting Zimmer", slug: "operate/self-hosting" },
            { label: "Deploying", slug: "operate/deploying" },
            { label: "Provisioning and secrets", slug: "operate/provisioning" },
            { label: "Secrets in the Parameter Store", slug: "operate/secrets-parameter-store" },
            { label: "SSH and tailnet access", slug: "operate/ssh-access" },
            { label: "Nested Docker for sessions", slug: "operate/nested-docker" },
            { label: "The private companion repo", slug: "operate/companion-repo" },
            { label: "Background jobs", slug: "operate/background-jobs" },
            { label: "Removing text from sessions", slug: "operate/removing-text" },
            { label: "Reaching the operator", slug: "operate/reaching-the-operator" },
            { label: "Observability", slug: "operate/observability" },
            { label: "Token spend", slug: "operate/costs" },
            { label: "Operating costs", slug: "operate/operating-costs" },
            { label: "Cycle time", slug: "operate/cycle-time" },
            { label: "The gate decision ledger", slug: "operate/gate-decisions" },
            { label: "The work backlog", slug: "operate/work-backlog" },
            { label: "The Issues view", slug: "operate/issues-view" },
            { label: "Testing philosophy", slug: "operate/testing" },
          ],
        },
        {
          label: "Reality check",
          items: [
            { label: "Known limitations", slug: "limitations" },
            { label: "Contributing to these docs", slug: "meta/contributing" },
          ],
        },
      ],
    }),
  ],
});
