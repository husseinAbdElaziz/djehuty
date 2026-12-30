//! Completion data for the Angular CLI.

const specs = @import("../specs.zig");
const Cmd = specs.Cmd;
const Opt = specs.Opt;

pub const cmd: Cmd = .{ .name = "ng", .desc = "Angular CLI", .subs = ng_subs, .opts = &.{
    .{ .names = &.{"--help"}, .desc = "Show help" },
    .{ .names = &.{"--version"}, .desc = "Show the Angular CLI version" },
} };

const ng_schematic_opts: []const Opt = &.{
    .{ .names = &.{ "-d", "--dry-run" }, .desc = "Show what would change, write nothing" },
    .{ .names = &.{"--force"}, .desc = "Overwrite existing files" },
    .{ .names = &.{"--defaults"}, .desc = "Do not ask for options that have a default" },
    .{ .names = &.{"--interactive"}, .desc = "Ask for missing input" },
    .{ .names = &.{"--help"}, .desc = "Show help" },
};

const ng_project_opt: []const Opt = &.{
    .{ .names = &.{"--project"}, .desc = "Project to add it to", .takes_arg = true },
};

const ng_component_only_opts: []const Opt = &.{
    .{ .names = &.{"--project"}, .desc = "Project to add it to", .takes_arg = true },
    .{ .names = &.{"--standalone"}, .desc = "Make it standalone, no NgModule" },
    .{ .names = &.{"--skip-tests"}, .desc = "Do not create the spec.ts test file" },
    .{ .names = &.{ "-s", "--inline-style" }, .desc = "Put the styles in the .ts file" },
    .{ .names = &.{ "-t", "--inline-template" }, .desc = "Put the template in the .ts file" },
    .{ .names = &.{"--style"}, .desc = "Stylesheet: css, scss, sass, less or none", .takes_arg = true },
    .{ .names = &.{"--flat"}, .desc = "Do not create a folder for it" },
    .{ .names = &.{ "-c", "--change-detection" }, .desc = "Change detection: Eager or OnPush", .takes_arg = true },
    .{ .names = &.{ "-m", "--module" }, .desc = "NgModule that declares it", .takes_arg = true },
    .{ .names = &.{"--export"}, .desc = "Export it from the NgModule" },
    .{ .names = &.{"--export-default"}, .desc = "Use a default export" },
    .{ .names = &.{ "-p", "--prefix" }, .desc = "Prefix for the selector", .takes_arg = true },
    .{ .names = &.{"--selector"}, .desc = "HTML selector to use", .takes_arg = true },
    .{ .names = &.{"--skip-selector"}, .desc = "Do not create a selector" },
    .{ .names = &.{"--skip-import"}, .desc = "Do not import it into the NgModule" },
    .{ .names = &.{ "-b", "--display-block" }, .desc = "Add display: block to the styles" },
    .{ .names = &.{ "-v", "--view-encapsulation" }, .desc = "Emulated, None or ShadowDom", .takes_arg = true },
    .{ .names = &.{"--type"}, .desc = "Type to add to the file name", .takes_arg = true },
    .{ .names = &.{"--add-type-to-class-name"}, .desc = "Add the type to the class name too" },
    .{ .names = &.{"--ng-html"}, .desc = "Use .ng.html for the template file" },
};

const ng_service_only_opts: []const Opt = &.{
    .{ .names = &.{"--project"}, .desc = "Project to add it to", .takes_arg = true },
    .{ .names = &.{"--skip-tests"}, .desc = "Do not create the spec.ts test file" },
    .{ .names = &.{"--flat"}, .desc = "Create the files at the top level" },
    .{ .names = &.{"--type"}, .desc = "Type to add to the file name", .takes_arg = true },
    .{ .names = &.{"--injectable"}, .desc = "Use @Injectable instead of @Service" },
    .{ .names = &.{"--add-type-to-class-name"}, .desc = "Add the type to the class name too" },
};

const ng_module_only_opts: []const Opt = &.{
    .{ .names = &.{"--routing"}, .desc = "Create a routing module" },
    .{ .names = &.{"--route"}, .desc = "Route path for a lazy-loaded module", .takes_arg = true },
    .{ .names = &.{"--routing-scope"}, .desc = "Routing scope: Child or Root", .takes_arg = true },
    .{ .names = &.{ "-m", "--module" }, .desc = "NgModule that declares it", .takes_arg = true },
    .{ .names = &.{"--project"}, .desc = "Project to add it to", .takes_arg = true },
    .{ .names = &.{"--flat"}, .desc = "Create the files at the top level" },
    .{ .names = &.{"--type-separator"}, .desc = "Character before the type in the file name", .takes_arg = true },
};

const ng_directive_only_opts: []const Opt = &.{
    .{ .names = &.{"--project"}, .desc = "Project to add it to", .takes_arg = true },
    .{ .names = &.{"--standalone"}, .desc = "Make it standalone, no NgModule" },
    .{ .names = &.{"--skip-tests"}, .desc = "Do not create the spec.ts test file" },
    .{ .names = &.{"--flat"}, .desc = "Create the files at the top level" },
    .{ .names = &.{ "-m", "--module" }, .desc = "NgModule that declares it", .takes_arg = true },
    .{ .names = &.{"--export"}, .desc = "Export it from the NgModule" },
    .{ .names = &.{ "-p", "--prefix" }, .desc = "Prefix for the selector", .takes_arg = true },
    .{ .names = &.{"--selector"}, .desc = "HTML selector to use", .takes_arg = true },
    .{ .names = &.{"--skip-import"}, .desc = "Do not import it into the NgModule" },
    .{ .names = &.{"--type"}, .desc = "Type to add to the file name", .takes_arg = true },
    .{ .names = &.{"--add-type-to-class-name"}, .desc = "Add the type to the class name too" },
};

const ng_pipe_only_opts: []const Opt = &.{
    .{ .names = &.{"--project"}, .desc = "Project to add it to", .takes_arg = true },
    .{ .names = &.{"--standalone"}, .desc = "Make it standalone, no NgModule" },
    .{ .names = &.{"--skip-tests"}, .desc = "Do not create the spec.ts test file" },
    .{ .names = &.{"--flat"}, .desc = "Create the files at the top level" },
    .{ .names = &.{ "-m", "--module" }, .desc = "NgModule that declares it", .takes_arg = true },
    .{ .names = &.{"--export"}, .desc = "Export it from the NgModule" },
    .{ .names = &.{"--skip-import"}, .desc = "Do not import it into the NgModule" },
    .{ .names = &.{"--type-separator"}, .desc = "Character before the type in the file name", .takes_arg = true },
};

const ng_guard_only_opts: []const Opt = &.{
    .{ .names = &.{ "--implements", "--guardType" }, .desc = "Guard types to create, like CanActivate", .takes_arg = true },
    .{ .names = &.{"--functional"}, .desc = "Make a function, not a class" },
    .{ .names = &.{"--project"}, .desc = "Project to add it to", .takes_arg = true },
    .{ .names = &.{"--skip-tests"}, .desc = "Do not create the spec.ts test file" },
    .{ .names = &.{"--flat"}, .desc = "Create the files at the top level" },
    .{ .names = &.{"--type-separator"}, .desc = "Character before the type in the file name", .takes_arg = true },
};

// For interceptor and resolver.
const ng_functional_only_opts: []const Opt = &.{
    .{ .names = &.{"--functional"}, .desc = "Make a function, not a class" },
    .{ .names = &.{"--project"}, .desc = "Project to add it to", .takes_arg = true },
    .{ .names = &.{"--skip-tests"}, .desc = "Do not create the spec.ts test file" },
    .{ .names = &.{"--flat"}, .desc = "Create the files at the top level" },
    .{ .names = &.{"--type-separator"}, .desc = "Character before the type in the file name", .takes_arg = true },
};

const ng_class_only_opts: []const Opt = &.{
    .{ .names = &.{"--project"}, .desc = "Project to add it to", .takes_arg = true },
    .{ .names = &.{"--skip-tests"}, .desc = "Do not create the spec.ts test file" },
    .{ .names = &.{"--type"}, .desc = "Type to add to the file name", .takes_arg = true },
};

const ng_interface_only_opts: []const Opt = &.{
    .{ .names = &.{"--project"}, .desc = "Project to add it to", .takes_arg = true },
    .{ .names = &.{"--prefix"}, .desc = "Prefix for the interface name", .takes_arg = true },
};

const ng_enum_only_opts: []const Opt = &.{
    .{ .names = &.{"--project"}, .desc = "Project to add it to", .takes_arg = true },
    .{ .names = &.{"--type"}, .desc = "Type to add to the file name", .takes_arg = true },
};

const ng_library_only_opts: []const Opt = &.{
    .{ .names = &.{ "-p", "--prefix" }, .desc = "Prefix for selectors", .takes_arg = true },
    .{ .names = &.{"--standalone"}, .desc = "Use the standalone API, no NgModules" },
    .{ .names = &.{"--skip-install"}, .desc = "Do not install packages" },
    .{ .names = &.{"--skip-package-json"}, .desc = "Do not add dependencies to package.json" },
    .{ .names = &.{"--skip-ts-config"}, .desc = "Do not add a path mapping to tsconfig.json" },
    .{ .names = &.{"--project-root"}, .desc = "Folder for the new library", .takes_arg = true },
    .{ .names = &.{"--entry-file"}, .desc = "Name of the public API file", .takes_arg = true },
    .{ .names = &.{"--test-runner"}, .desc = "Unit test runner: vitest or karma", .takes_arg = true },
};

const ng_application_only_opts: []const Opt = &.{
    .{ .names = &.{"--routing"}, .desc = "Set up routing" },
    .{ .names = &.{"--style"}, .desc = "Stylesheet: css, scss, sass, less or tailwind", .takes_arg = true },
    .{ .names = &.{"--ssr"}, .desc = "Set up server-side rendering" },
    .{ .names = &.{"--standalone"}, .desc = "Use the standalone API, no NgModules" },
    .{ .names = &.{"--strict"}, .desc = "Stricter bundle budgets" },
    .{ .names = &.{ "-p", "--prefix" }, .desc = "Prefix for selectors", .takes_arg = true },
    .{ .names = &.{ "-s", "--inline-style" }, .desc = "Put the styles in the .ts file" },
    .{ .names = &.{ "-t", "--inline-template" }, .desc = "Put the template in the .ts file" },
    .{ .names = &.{ "-S", "--skip-tests" }, .desc = "Do not create spec.ts test files" },
    .{ .names = &.{"--skip-install"}, .desc = "Do not install packages" },
    .{ .names = &.{"--skip-package-json"}, .desc = "Do not add dependencies to package.json" },
    .{ .names = &.{"--minimal"}, .desc = "No testing frameworks" },
    .{ .names = &.{"--zoneless"}, .desc = "Make an app that does not use zone.js" },
    .{ .names = &.{"--project-root"}, .desc = "Folder for the new application", .takes_arg = true },
    .{ .names = &.{"--test-runner"}, .desc = "Unit test runner: vitest or karma", .takes_arg = true },
    .{ .names = &.{"--view-encapsulation"}, .desc = "View encapsulation mode", .takes_arg = true },
    .{ .names = &.{"--file-name-style-guide"}, .desc = "File naming style: 2025 or 2016", .takes_arg = true },
};

const ng_component_opts: []const Opt = ng_component_only_opts ++ ng_schematic_opts;
const ng_service_opts: []const Opt = ng_service_only_opts ++ ng_schematic_opts;
const ng_module_opts: []const Opt = ng_module_only_opts ++ ng_schematic_opts;
const ng_directive_opts: []const Opt = ng_directive_only_opts ++ ng_schematic_opts;
const ng_pipe_opts: []const Opt = ng_pipe_only_opts ++ ng_schematic_opts;
const ng_guard_opts: []const Opt = ng_guard_only_opts ++ ng_schematic_opts;
const ng_functional_opts: []const Opt = ng_functional_only_opts ++ ng_schematic_opts;
const ng_class_opts: []const Opt = ng_class_only_opts ++ ng_schematic_opts;
const ng_interface_opts: []const Opt = ng_interface_only_opts ++ ng_schematic_opts;
const ng_enum_opts: []const Opt = ng_enum_only_opts ++ ng_schematic_opts;
const ng_library_opts: []const Opt = ng_library_only_opts ++ ng_schematic_opts;
const ng_application_opts: []const Opt = ng_application_only_opts ++ ng_schematic_opts;
const ng_project_schematic_opts: []const Opt = ng_project_opt ++ ng_schematic_opts;

const ng_generate_subs: []const Cmd = &.{
    .{ .name = "component", .desc = "Create a component", .opts = ng_component_opts },
    .{ .name = "service", .desc = "Create a service", .opts = ng_service_opts },
    .{ .name = "directive", .desc = "Create a directive", .opts = ng_directive_opts },
    .{ .name = "pipe", .desc = "Create a pipe", .opts = ng_pipe_opts },
    .{ .name = "guard", .desc = "Create a route guard", .opts = ng_guard_opts },
    .{ .name = "interceptor", .desc = "Create an HTTP interceptor", .opts = ng_functional_opts },
    .{ .name = "module", .desc = "Create an NgModule", .opts = ng_module_opts },
    .{ .name = "interface", .desc = "Create an interface", .opts = ng_interface_opts },
    .{ .name = "class", .desc = "Create a class", .opts = ng_class_opts },
    .{ .name = "enum", .desc = "Create an enum", .opts = ng_enum_opts },
    .{ .name = "resolver", .desc = "Create a route resolver", .opts = ng_functional_opts },
    .{ .name = "library", .desc = "Create a library project", .opts = ng_library_opts },
    .{ .name = "application", .desc = "Create an application in the workspace", .opts = ng_application_opts },
    .{ .name = "environments", .desc = "Create environment files", .opts = ng_project_schematic_opts },
    .{ .name = "config", .desc = "Create config files for the project", .opts = ng_project_schematic_opts },
    .{ .name = "web-worker", .desc = "Create a web worker", .opts = ng_project_schematic_opts },
    .{ .name = "service-worker", .desc = "Add a service worker to the project", .opts = ng_project_schematic_opts },
    .{ .name = "app-shell", .desc = "Set up an app shell for the build", .opts = ng_project_schematic_opts },
    .{ .name = "entry-point", .desc = "Create a second entry point in a library", .opts = ng_project_schematic_opts },
    .{ .name = "ai-config", .desc = "Create config files for AI tools", .opts = ng_schematic_opts },
    .{ .name = "c", .desc = "Create a component", .opts = ng_component_opts },
    .{ .name = "s", .desc = "Create a service", .opts = ng_service_opts },
    .{ .name = "d", .desc = "Create a directive", .opts = ng_directive_opts },
    .{ .name = "p", .desc = "Create a pipe", .opts = ng_pipe_opts },
    .{ .name = "g", .desc = "Create a route guard", .opts = ng_guard_opts },
    .{ .name = "m", .desc = "Create an NgModule", .opts = ng_module_opts },
    .{ .name = "i", .desc = "Create an interface", .opts = ng_interface_opts },
    .{ .name = "cl", .desc = "Create a class", .opts = ng_class_opts },
    .{ .name = "e", .desc = "Create an enum", .opts = ng_enum_opts },
    .{ .name = "r", .desc = "Create a route resolver", .opts = ng_functional_opts },
    .{ .name = "lib", .desc = "Create a library project", .opts = ng_library_opts },
    .{ .name = "app", .desc = "Create an application in the workspace", .opts = ng_application_opts },
};

const ng_new_only_opts: []const Opt = &.{
    .{ .names = &.{"--style"}, .desc = "Stylesheet: css, scss, sass, less or tailwind", .takes_arg = true },
    .{ .names = &.{"--routing"}, .desc = "Turn on routing in the first app" },
    .{ .names = &.{"--ssr"}, .desc = "Set up server-side rendering" },
    .{ .names = &.{"--skip-install"}, .desc = "Do not install packages" },
    .{ .names = &.{ "-g", "--skip-git" }, .desc = "Do not create a git repo" },
    .{ .names = &.{ "-S", "--skip-tests" }, .desc = "Do not create spec.ts test files" },
    .{ .names = &.{"--package-manager"}, .desc = "npm, pnpm, yarn or bun", .takes_arg = true },
    .{ .names = &.{"--directory"}, .desc = "Folder to create the workspace in", .takes_arg = true },
    .{ .names = &.{ "-p", "--prefix" }, .desc = "Prefix for selectors", .takes_arg = true },
    .{ .names = &.{"--standalone"}, .desc = "Use the standalone API, no NgModules" },
    .{ .names = &.{"--strict"}, .desc = "Stricter type checks and bundle budgets" },
    .{ .names = &.{"--minimal"}, .desc = "No testing frameworks" },
    .{ .names = &.{"--create-application"}, .desc = "Create the first app in the workspace" },
    .{ .names = &.{"--commit"}, .desc = "Make the first git commit" },
    .{ .names = &.{ "-s", "--inline-style" }, .desc = "Put the styles in the .ts file" },
    .{ .names = &.{ "-t", "--inline-template" }, .desc = "Put the template in the .ts file" },
    .{ .names = &.{"--zoneless"}, .desc = "Make an app that does not use zone.js" },
    .{ .names = &.{"--test-runner"}, .desc = "Unit test runner: vitest or karma", .takes_arg = true },
    .{ .names = &.{"--view-encapsulation"}, .desc = "View encapsulation mode", .takes_arg = true },
    .{ .names = &.{"--new-project-root"}, .desc = "Folder for new projects in the workspace", .takes_arg = true },
    .{ .names = &.{"--file-name-style-guide"}, .desc = "File naming style: 2025 or 2016", .takes_arg = true },
    .{ .names = &.{"--ai-config"}, .desc = "AI tools to create config files for", .takes_arg = true },
    .{ .names = &.{ "-c", "--collection" }, .desc = "Schematics collection to use", .takes_arg = true },
};

const ng_new_opts: []const Opt = ng_new_only_opts ++ ng_schematic_opts;

const ng_configuration_opt: []const Opt = &.{
    .{ .names = &.{ "-c", "--configuration" }, .desc = "Named builder configurations to use", .takes_arg = true },
    .{ .names = &.{"--help"}, .desc = "Show help" },
};

const ng_subs: []const Cmd = &.{
    .{ .name = "serve", .desc = "Build and serve the app, rebuild on changes" },
    .{ .name = "build", .desc = "Build an app or a library" },
    .{ .name = "generate", .desc = "Create or change files from a schematic", .subs = ng_generate_subs, .opts = ng_schematic_opts },
    .{ .name = "test", .desc = "Run the unit tests of a project" },
    .{ .name = "new", .desc = "Create a new Angular workspace", .opts = ng_new_opts },
    .{ .name = "add", .desc = "Add a library to the project", .opts = &.{
        .{ .names = &.{"--skip-confirmation"}, .desc = "Do not ask before installing" },
        .{ .names = &.{"--registry"}, .desc = "npm registry to use", .takes_arg = true },
        .{ .names = &.{"--verbose"}, .desc = "Show more details" },
        .{ .names = &.{ "-d", "--dry-run" }, .desc = "Show what would change, write nothing" },
        .{ .names = &.{"--force"}, .desc = "Overwrite existing files" },
        .{ .names = &.{"--defaults"}, .desc = "Do not ask for options that have a default" },
        .{ .names = &.{"--interactive"}, .desc = "Ask for missing input" },
        .{ .names = &.{"--help"}, .desc = "Show help" },
    } },
    .{ .name = "update", .desc = "Update the workspace and its dependencies", .opts = &.{
        .{ .names = &.{"--force"}, .desc = "Ignore peer dependency mismatches" },
        .{ .names = &.{"--next"}, .desc = "Use the prerelease version" },
        .{ .names = &.{"--migrate-only"}, .desc = "Only run migrations, do not update" },
        .{ .names = &.{"--name"}, .desc = "Name of the migration to run", .takes_arg = true },
        .{ .names = &.{"--from"}, .desc = "Version to migrate from", .takes_arg = true },
        .{ .names = &.{"--to"}, .desc = "Version to migrate up to", .takes_arg = true },
        .{ .names = &.{"--allow-dirty"}, .desc = "Allow changed or untracked files" },
        .{ .names = &.{ "-C", "--create-commits" }, .desc = "Make commits for updates and migrations" },
        .{ .names = &.{"--verbose"}, .desc = "Show more details" },
        .{ .names = &.{"--help"}, .desc = "Show help" },
    } },
    .{ .name = "lint", .desc = "Run the lint tools on a project", .opts = ng_configuration_opt },
    .{ .name = "e2e", .desc = "Build, serve and run end-to-end tests", .opts = ng_configuration_opt },
    .{ .name = "run", .desc = "Run an Architect target" },
    .{ .name = "config", .desc = "Read or set values in angular.json", .opts = &.{
        .{ .names = &.{ "-g", "--global" }, .desc = "Use the global config in your home folder" },
        .{ .names = &.{"--help"}, .desc = "Show help" },
    } },
    .{ .name = "deploy", .desc = "Run the deploy builder of a project", .opts = ng_configuration_opt },
    .{ .name = "extract-i18n", .desc = "Extract i18n messages from the source code" },
    .{ .name = "cache", .desc = "Set up the disk cache and show its stats", .subs = &.{
        .{ .name = "clean", .desc = "Delete the disk cache" },
        .{ .name = "info", .desc = "Print the cache settings and stats" },
        .{ .name = "enable", .desc = "Turn on the disk cache" },
        .{ .name = "disable", .desc = "Turn off the disk cache" },
        .{ .name = "on", .desc = "Turn on the disk cache" },
        .{ .name = "off", .desc = "Turn off the disk cache" },
    } },
    .{ .name = "analytics", .desc = "Set up sharing of CLI usage data", .subs = &.{
        .{ .name = "info", .desc = "Print the analytics settings" },
        .{ .name = "enable", .desc = "Turn on analytics" },
        .{ .name = "disable", .desc = "Turn off analytics" },
        .{ .name = "prompt", .desc = "Ask whether to turn analytics on" },
        .{ .name = "on", .desc = "Turn on analytics" },
        .{ .name = "off", .desc = "Turn off analytics" },
    } },
    .{ .name = "completion", .desc = "Set up autocompletion for your terminal", .subs = &.{
        .{ .name = "script", .desc = "Print the bash and zsh completion script" },
    } },
    .{ .name = "version", .desc = "Show the Angular CLI version" },
    .{ .name = "g", .desc = "Create or change files from a schematic", .subs = ng_generate_subs, .opts = ng_schematic_opts },
    .{ .name = "s", .desc = "Build and serve the app, rebuild on changes" },
    .{ .name = "dev", .desc = "Build and serve the app, rebuild on changes" },
    .{ .name = "b", .desc = "Build an app or a library" },
    .{ .name = "t", .desc = "Run the unit tests of a project" },
    .{ .name = "n", .desc = "Create a new Angular workspace", .opts = ng_new_opts },
    .{ .name = "e", .desc = "Build, serve and run end-to-end tests", .opts = ng_configuration_opt },
    .{ .name = "v", .desc = "Show the Angular CLI version" },
};
