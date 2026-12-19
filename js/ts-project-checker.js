"use strict";

const fs = require("node:fs");
const { createRequire } = require("node:module");
const path = require("node:path");
const { pathToFileURL } = require("node:url");
const { T } = require("./estree-adapter");

const ruleName = "no-floating-promises";
const requiredVersion = "7.1.2";
const supportedExpressions = new Map([
  ["CallExpression", "CallExpression"],
  ["Identifier", "Identifier"],
  ["MemberExpression", "PropertyAccessExpression"],
  ["NewExpression", "NewExpression"],
]);

function tsFailure(message) {
  return new Error(`--ts-project: ${message}`);
}

function validate(diagnostics, subject) {
  const error = diagnostics.find(d => d.category === 1);
  if (error) throw tsFailure(`${subject}: TS${error.code}: ${error.text}`);
}

function directiveFilter(ast) {
  // Use parser comments so directive-looking strings cannot suppress reports.
  const directives = [];
  for (const comment of ast.root().comments) {
    const match = /^[ \t]*ez-(disable-next-line|disable|enable)(?=$|[ \t*\n])(.*)/s.exec(comment.value);
    if (!match) continue;
    const name = match[2].replace(/^[ \t]+|[ \t*/]+$/g, "");
    if (!name || name === ruleName || match[2].trimStart().startsWith("*")) {
      directives.push({ kind: match[1], line: comment.loc.start.line });
    }
  }
  return line => {
    let disabled = false;
    for (const directive of directives) {
      if (directive.line > line) break;
      if (directive.kind === "disable-next-line") {
        if (directive.line + 1 === line) return true;
      } else {
        disabled = directive.kind === "disable";
      }
    }
    return disabled;
  };
}

async function openProject(configPath) {
  if (!fs.existsSync(configPath)) throw tsFailure(`config file not found: ${configPath}`);
  const resolve = createRequire(configPath);
  let sync, syntax;
  try {
    const { version } = resolve("typescript/package.json");
    if (version !== requiredVersion) throw new Error(`found TypeScript ${version}`);
    [sync, syntax] = await Promise.all(
      ["typescript/sync", "typescript/ast"].map(id => import(pathToFileURL(resolve.resolve(id)).href)),
    );
  } catch (error) {
    throw tsFailure(`install typescript@${requiredVersion} beside ${configPath} (${error.message})`);
  }

  const { API, TypeFlags } = sync;
  const { SyntaxKind } = syntax;
  let api;
  try {
    api = new API();
  } catch (error) {
    throw tsFailure(`could not start TypeScript ${requiredVersion}: ${error.message}`);
  }
  let snapshot;
  function close() {
    try {
      snapshot?.dispose();
    } finally {
      api.close();
    }
  }

  try {
    validate(api.parseConfigFile(configPath).errors, configPath);
    snapshot = api.createSnapshot({ openProjects: [configPath], ensurePrograms: true });
    const project = snapshot.getConfiguredProject(configPath);
    if (!project?.program) throw tsFailure(`could not open configured project ${configPath}`);
    const { program, checker } = project;
    validate(program.getProgramDiagnostics(), configPath);
    validate(program.getGlobalDiagnostics(), configPath);

    const promiseTypes = new Map();
    function isPromise(type) {
      if (promiseTypes.has(type.id)) return promiseTypes.get(type.id);
      const symbol = type.getSymbol();
      const promise = type.isUnionType() || type.isIntersectionType()
        ? type.getTypes().some(isPromise)
        : symbol?.name === "Promise" && symbol.declarations.some(declaration => {
            const source = declaration.resolve()?.getSourceFile();
            return source && program.isSourceFileDefaultLibrary(source);
          });
      promiseTypes.set(type.id, promise);
      return promise;
    }

    function messageFor(expression, file) {
      const type = checker.getTypeAtLocation(expression);
      if (type.isErrorType()) throw tsFailure(`unresolved expression type in ${file} at offset ${expression.getStart()}`);
      if (!isPromise(type)) return;

      // Keep the native rule's receiver-chain handling for ordinary property
      // calls. Computed names and spread handlers stay with the native rule.
      let messageId = "floatingVoid";
      for (let call = expression; call.kind === SyntaxKind.CallExpression; ) {
        const member = call.expression;
        if (member.kind === SyntaxKind.ElementAccessExpression) return;
        if (member.kind !== SyntaxKind.PropertyAccessExpression) break;
        const name = member.name.text;
        if (name === "catch" || name === "then") {
          if (!isPromise(checker.getTypeAtLocation(member.expression))) return;
          if (call.arguments.some(arg => arg.kind === SyntaxKind.SpreadElement)) return;
          const handler = call.arguments[name === "catch" ? 0 : 1];
          if (handler) {
            const handlerType = checker.getTypeAtLocation(handler);
            if (handlerType.isErrorType()) throw tsFailure(`unresolved rejection handler in ${file} at offset ${handler.getStart()}`);
            const parts = handlerType.isUnionType() ? handlerType.getTypes() : [handlerType];
            if (parts.some(part => part.flags & (TypeFlags.Any | TypeFlags.Unknown))) return;
            if (parts.every(part => part.getCallSignatures().length > 0)) {
              return messageId === "floatingUselessRejectionHandlerVoid" ? messageId : undefined;
            }
          }
          if (call === expression && (handler || name === "catch")) {
            messageId = "floatingUselessRejectionHandlerVoid";
          }
        }
        call = member.expression;
      }
      return messageId;
    }

    function check(file, ast, existing, severity) {
      const filename = path.resolve(file);
      const source = program.getSourceFile(filename);
      if (!source) throw tsFailure(`${file} is outside configured project ${configPath}`);
      if (ast.source !== source.text) throw tsFailure(`source mismatch for ${file}`);
      validate(program.getSyntacticDiagnostics(filename), file);

      const statements = new Map();
      function visit(node) {
        if (node.kind === SyntaxKind.ExpressionStatement) {
          const key = `${node.getStart(source)}:${node.end}`;
          statements.set(key, statements.has(key) ? null : node.expression);
        }
        node.forEachChild(visit);
      }
      visit(source);

      const suppressed = directiveFilter(ast);
      const reported = new Set(existing.filter(d => d.ruleId === ruleName)
        .map(d => `${d.line}:${d.column}:${d.endLine}:${d.endColumn}`));
      const reports = [];
      for (let index = 0; index < ast.nodeCount; index++) {
        if (ast._nodeTags[index] !== T.expression_stmt) continue;
        const statement = ast.node(index);
        const expr = statement.expression;
        const kind = supportedExpressions.get(expr?.type);
        if (!kind || (expr.type === "MemberExpression" && expr.computed)) continue;
        const { start, end } = statement.loc;
        if (suppressed(start.line)) continue;
        const span = `${start.line}:${start.column + 1}:${end.line}:${end.column + 1}`;
        if (reported.has(span)) continue;
        const target = statements.get(`${statement.start}:${statement.end}`);
        if (!target || target.kind !== SyntaxKind[kind] ||
            target.getStart(source) !== expr.start || target.end !== expr.end) {
          throw tsFailure(`could not map expression in ${file} at offsets ${expr.start}–${expr.end}`);
        }
        const messageId = messageFor(target, file);
        if (!messageId) continue;
        reported.add(span);
        reports.push({ ruleName, messageId, severity, line: start.line, col: start.column,
          endLine: end.line, endCol: end.column });
      }
      return { reports, suppressed };
    }

    return { check, close };
  } catch (error) {
    close();
    throw error;
  }
}

module.exports = { openProject };
