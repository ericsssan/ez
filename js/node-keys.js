"use strict";
// Own enumerable keys for ez nodes, as on the nodes of ESLint's parsers.
//
// An ez node reads its fields from the parse buffer through getters on its
// prototype, and its own properties are internal (`_ast`, `_parent`, ...).
// Object.keys(), Object.entries() and spread only see own properties,
// so a rule that walks a node through them found no children, and found
// `_parent`, which leads back up. react-hooks/exhaustive-deps never finished
// because of that (#106).
//
// completeNode() gives a node the keys that espree, or @typescript-eslint/parser
// for TypeScript, puts on it, and hides the internal ones. Nodes with keys of
// their own no longer share one hidden class, which makes every read slower, so
// only nodes that reach a rule that may list keys are completed. The accessors
// complete the nodes and lists they return. Tokens, comments and other objects
// stay as they are, and so do nodes that such a rule never reads.

// In the order the parsers create them. `type`, `start`, `end`, `loc`, `range`
// and `parent` are left out because every node has them.
const ESPREE_KEYS = {
  ArrayExpression: "elements",
  ArrayPattern: "elements",
  ArrowFunctionExpression: "id expression generator async params body",
  AssignmentExpression: "operator left right",
  AssignmentPattern: "left right",
  AwaitExpression: "argument",
  BinaryExpression: "left operator right",
  BlockStatement: "body",
  BreakStatement: "label",
  CallExpression: "callee arguments optional",
  CatchClause: "param body",
  ChainExpression: "expression",
  ClassBody: "body",
  ClassDeclaration: "id superClass body",
  ClassExpression: "id superClass body",
  ConditionalExpression: "test consequent alternate",
  ContinueStatement: "label",
  DebuggerStatement: "",
  DoWhileStatement: "body test",
  EmptyStatement: "",
  ExportAllDeclaration: "exported source attributes",
  ExportDefaultDeclaration: "declaration",
  ExportNamedDeclaration: "declaration specifiers source attributes",
  ExportSpecifier: "local exported",
  ExpressionStatement: "expression directive",
  ForInStatement: "left right body",
  ForOfStatement: "await left right body",
  ForStatement: "init test update body",
  FunctionDeclaration: "id expression generator async params body",
  FunctionExpression: "id expression generator async params body",
  Identifier: "name",
  IfStatement: "test consequent alternate",
  ImportAttribute: "key value",
  ImportDeclaration: "specifiers source attributes",
  ImportDefaultSpecifier: "local",
  ImportExpression: "source options",
  ImportNamespaceSpecifier: "local",
  ImportSpecifier: "imported local",
  JSXAttribute: "name value",
  JSXClosingElement: "name",
  JSXClosingFragment: "",
  JSXElement: "openingElement closingElement children",
  JSXEmptyExpression: "",
  JSXExpressionContainer: "expression",
  JSXFragment: "openingFragment closingFragment children",
  JSXIdentifier: "name",
  JSXMemberExpression: "object property",
  JSXNamespacedName: "namespace name",
  JSXOpeningElement: "attributes name selfClosing",
  JSXOpeningFragment: "attributes selfClosing",
  JSXSpreadAttribute: "argument",
  JSXSpreadChild: "expression",
  JSXText: "value raw",
  LabeledStatement: "body label",
  Literal: "value raw regex bigint",
  LogicalExpression: "left operator right",
  MemberExpression: "object property computed optional",
  MetaProperty: "meta property",
  MethodDefinition: "static computed key kind value",
  NewExpression: "callee arguments",
  ObjectExpression: "properties",
  ObjectPattern: "properties",
  PrivateIdentifier: "name",
  Program: "body sourceType",
  Property: "method shorthand computed key value kind",
  PropertyDefinition: "static computed key value",
  RestElement: "argument",
  ReturnStatement: "argument",
  SequenceExpression: "expressions",
  SpreadElement: "argument",
  StaticBlock: "body",
  Super: "",
  SwitchCase: "consequent test",
  SwitchStatement: "discriminant cases",
  TaggedTemplateExpression: "tag quasi",
  TemplateElement: "value tail",
  TemplateLiteral: "expressions quasis",
  ThisExpression: "",
  ThrowStatement: "argument",
  TryStatement: "block handler finalizer",
  UnaryExpression: "operator prefix argument",
  UpdateExpression: "operator prefix argument",
  VariableDeclaration: "declarations kind",
  VariableDeclarator: "id init",
  WhileStatement: "test body",
  WithStatement: "object body",
  YieldExpression: "delegate argument",
};

const TS_KEYS = {
  AccessorProperty: "accessibility computed declare decorators definite key optional override readonly static typeAnnotation value",
  ArrayExpression: "elements",
  ArrayPattern: "decorators elements optional typeAnnotation",
  ArrowFunctionExpression: "async body expression generator id params returnType typeParameters",
  AssignmentExpression: "operator left right",
  AssignmentPattern: "decorators left optional right typeAnnotation",
  AwaitExpression: "argument",
  BinaryExpression: "operator left right",
  BlockStatement: "body",
  BreakStatement: "label",
  CallExpression: "arguments callee optional typeArguments",
  CatchClause: "body param",
  ChainExpression: "expression",
  ClassBody: "body",
  ClassDeclaration: "abstract body declare decorators id implements superClass superTypeArguments typeParameters",
  ClassExpression: "abstract body declare decorators id implements superClass superTypeArguments typeParameters",
  ConditionalExpression: "alternate consequent test",
  ContinueStatement: "label",
  DebuggerStatement: "",
  Decorator: "expression",
  DoWhileStatement: "body test",
  EmptyStatement: "",
  ExportAllDeclaration: "attributes exported exportKind source",
  ExportDefaultDeclaration: "declaration exportKind",
  ExportNamedDeclaration: "attributes declaration exportKind source specifiers",
  ExportSpecifier: "exported exportKind local",
  ExpressionStatement: "directive expression",
  ForInStatement: "body left right",
  ForOfStatement: "await body left right",
  ForStatement: "body init test update",
  FunctionDeclaration: "async body declare expression generator id params returnType typeParameters",
  FunctionExpression: "async body declare expression generator id params returnType typeParameters",
  Identifier: "decorators name optional typeAnnotation",
  IfStatement: "alternate consequent test",
  ImportAttribute: "key value",
  ImportDeclaration: "attributes importKind phase source specifiers",
  ImportDefaultSpecifier: "local",
  ImportExpression: "options phase source",
  ImportNamespaceSpecifier: "local",
  ImportSpecifier: "imported importKind local",
  JSXAttribute: "name value",
  JSXClosingElement: "name",
  JSXClosingFragment: "",
  JSXElement: "children closingElement openingElement",
  JSXEmptyExpression: "",
  JSXExpressionContainer: "expression",
  JSXFragment: "children closingFragment openingFragment",
  JSXIdentifier: "name",
  JSXMemberExpression: "object property",
  JSXNamespacedName: "name namespace",
  JSXOpeningElement: "attributes name selfClosing typeArguments",
  JSXOpeningFragment: "",
  JSXSpreadAttribute: "argument",
  JSXSpreadChild: "expression",
  JSXText: "raw value",
  LabeledStatement: "body label",
  Literal: "raw value bigint regex",
  LogicalExpression: "operator left right",
  MemberExpression: "computed object optional property",
  MetaProperty: "meta property",
  MethodDefinition: "accessibility computed decorators key kind optional override static value",
  NewExpression: "arguments callee typeArguments",
  ObjectExpression: "properties",
  ObjectPattern: "decorators optional properties typeAnnotation",
  PrivateIdentifier: "name",
  Program: "body sourceType",
  Property: "computed key kind method optional shorthand value",
  PropertyDefinition: "accessibility computed declare decorators definite key optional override readonly static typeAnnotation value",
  RestElement: "argument decorators optional typeAnnotation value",
  ReturnStatement: "argument",
  SequenceExpression: "expressions",
  SpreadElement: "argument",
  StaticBlock: "body",
  Super: "",
  SwitchCase: "consequent test",
  SwitchStatement: "cases discriminant",
  TSAbstractAccessorProperty: "accessibility computed declare decorators definite key optional override readonly static typeAnnotation value",
  TSAbstractMethodDefinition: "accessibility computed decorators key kind optional override static value",
  TSAbstractPropertyDefinition: "accessibility computed declare decorators definite key optional override readonly static typeAnnotation value",
  TSAnyKeyword: "",
  TSArrayType: "elementType",
  TSAsExpression: "expression typeAnnotation",
  TSBigIntKeyword: "",
  TSBooleanKeyword: "",
  TSCallSignatureDeclaration: "params returnType typeParameters",
  TSClassImplements: "expression typeArguments",
  TSConditionalType: "checkType extendsType falseType trueType",
  TSConstructSignatureDeclaration: "params returnType typeParameters",
  TSConstructorType: "abstract params returnType typeParameters",
  TSDeclareFunction: "async body declare expression generator id params returnType typeParameters",
  TSEmptyBodyFunctionExpression: "async body declare expression generator id params returnType typeParameters",
  TSEnumBody: "members",
  TSEnumDeclaration: "body const declare id",
  TSEnumMember: "id initializer",
  TSExportAssignment: "expression",
  TSExternalModuleReference: "expression",
  TSFunctionType: "params returnType typeParameters",
  TSImportEqualsDeclaration: "id importKind moduleReference",
  TSImportType: "options qualifier source typeArguments",
  TSIndexSignature: "accessibility parameters readonly static typeAnnotation",
  TSIndexedAccessType: "indexType objectType",
  TSInferType: "typeParameter",
  TSInstantiationExpression: "expression typeArguments",
  TSInterfaceBody: "body",
  TSInterfaceDeclaration: "body declare extends id typeParameters",
  TSInterfaceHeritage: "expression typeArguments",
  TSIntersectionType: "types",
  TSIntrinsicKeyword: "",
  TSLiteralType: "literal",
  TSMappedType: "constraint key nameType optional readonly typeAnnotation",
  TSMethodSignature: "accessibility computed key kind optional params readonly returnType static typeParameters",
  TSModuleBlock: "body",
  TSModuleDeclaration: "kind body declare global id",
  TSNamedTupleMember: "elementType label optional",
  TSNamespaceExportDeclaration: "id",
  TSNeverKeyword: "",
  TSNonNullExpression: "expression",
  TSNullKeyword: "",
  TSNumberKeyword: "",
  TSObjectKeyword: "",
  TSOptionalType: "typeAnnotation",
  TSParameterProperty: "accessibility decorators override parameter readonly static",
  TSPropertySignature: "accessibility computed key optional readonly static typeAnnotation",
  TSQualifiedName: "left right",
  TSRestType: "typeAnnotation",
  TSSatisfiesExpression: "expression typeAnnotation",
  TSStringKeyword: "",
  TSSymbolKeyword: "",
  TSTemplateLiteralType: "quasis types",
  TSThisType: "",
  TSTupleType: "elementTypes",
  TSTypeAliasDeclaration: "declare id typeAnnotation typeParameters",
  TSTypeAnnotation: "typeAnnotation",
  TSTypeAssertion: "expression typeAnnotation",
  TSTypeLiteral: "members",
  TSTypeOperator: "operator typeAnnotation",
  TSTypeParameter: "const constraint default in name out",
  TSTypeParameterDeclaration: "params",
  TSTypeParameterInstantiation: "params",
  TSTypePredicate: "asserts parameterName typeAnnotation",
  TSTypeQuery: "exprName typeArguments",
  TSTypeReference: "typeArguments typeName",
  TSUndefinedKeyword: "",
  TSUnionType: "types",
  TSUnknownKeyword: "",
  TSVoidKeyword: "",
  TaggedTemplateExpression: "quasi tag typeArguments",
  TemplateElement: "tail value",
  TemplateLiteral: "expressions quasis",
  ThisExpression: "",
  ThrowStatement: "argument",
  TryStatement: "block finalizer handler",
  UnaryExpression: "argument operator prefix",
  UpdateExpression: "argument operator prefix",
  VariableDeclaration: "declarations declare kind",
  VariableDeclarator: "definite id init",
  WhileStatement: "body test",
  WithStatement: "body object",
  YieldExpression: "argument delegate",
};

// espree sets these on some nodes of a type only.
const OPTIONAL_KEYS = new Set(["directive", "regex", "bigint"]);

// Keys the parsers set to false rather than undefined when they do not apply.
const FALSE_BY_DEFAULT = new Set([
  "abstract", "computed", "const", "declare", "definite", "delegate", "expression", "generator", "in", "async",
  "method", "optional", "out", "override", "prefix", "readonly", "shorthand", "static",
]);

const INTERNAL_KEYS = ["_ast", "_i", "_tag", "_parent", "_loc", "_range", "_cachedName"];
const HIDDEN = { enumerable: false };
// A property of the node, as reading it is faster than looking the node up in a set.
const COMPLETED = { value: true };

/** Own enumerable keys of a node of `type`, or null if the parsers have no such type. */
function nodeKeys(type, typescript) {
  const keys = (typescript ? TS_KEYS : ESPREE_KEYS)[type] ?? TS_KEYS[type];
  if (keys === undefined) return null;
  const position = typescript ? ["loc", "range"] : ["start", "end", "loc", "range"];
  return ["type", ...position, ...keys.split(" ").filter(Boolean), "parent"];
}

function _plainKey(key) {
  return { value: FALSE_BY_DEFAULT.has(key) ? false : undefined, writable: true, enumerable: true, configurable: true };
}

/** Complete what `holder[key]` returned: a node, a list of nodes or a plain value. */
function _completeValue(value, typescript, holder) {
  if (value === null || typeof value !== "object" || value._completed === true) return value;
  if (Array.isArray(value)) {
    if (value.length === 0) return value;
    // A getter returns the same list each time, so its nodes are completed once.
    Object.defineProperty(value, "_completed", COMPLETED);
    for (let i = 0; i < value.length; i++) _completeValue(value[i], typescript, holder);
  } else if (typeof value.type === "string") {
    _complete(value, typescript, holder);
  }
  return value;
}

/** The accessor for `key`, which completes what `d` returns. */
function _completing(d, key, typescript) {
  const { get, set } = d;
  const hasHolder = key !== "parent";
  const accessor = function () {
    const value = get.call(this);
    return value === null || typeof value !== "object" || value._completed === true ? value
      : _completeValue(value, typescript, hasHolder ? this : undefined);
  };
  return { get: accessor, set, enumerable: true, configurable: true };
}

// ── Nodes backed by the parse buffer ────────────────────────────

const _shapes = [new Map(), new Map()]; // by language: prototype → type → shape

function _findGetter(proto, key) {
  for (let p = proto; p !== null; p = Object.getPrototypeOf(p)) {
    const d = Object.getOwnPropertyDescriptor(p, key);
    if (d !== undefined) return d.get === undefined ? null : d;
  }
  return null;
}

function _shapeFor(proto, type, typescript) {
  const byProto = _shapes[typescript ? 1 : 0];
  let byType = byProto.get(proto);
  if (byType === undefined) byProto.set(proto, byType = new Map());
  let shape = byType.get(type);
  if (shape !== undefined) return shape;
  const descriptors = { _completed: COMPLETED };
  const optional = [];
  for (const key of INTERNAL_KEYS) descriptors[key] = HIDDEN;
  for (const key of nodeKeys(type, typescript) ?? ["loc", "range", "parent"]) {
    if (key === "type") continue; // already an own property
    const getter = _findGetter(proto, key);
    const d = getter === null ? _plainKey(key) : _completing(getter, key, typescript);
    if (OPTIONAL_KEYS.has(key) && !(typescript && key === "directive")) optional.push([key, d]);
    else descriptors[key] = d;
  }
  shape = { descriptors, optional };
  byType.set(type, shape);
  return shape;
}

function _completeBufferNode(node, typescript) {
  // A Reference may have pinned `parent` as an own data property.
  const parent = Object.getOwnPropertyDescriptor(node, "parent");
  if (parent !== undefined) node._parent = parent.value;
  const shape = _shapeFor(Object.getPrototypeOf(node), node.type, typescript);
  Object.defineProperties(node, shape.descriptors);
  for (const [key, d] of shape.optional) {
    // The node's constructor has already set `regex` and `bigint`.
    if (!Object.hasOwn(node, key) && node[key] !== undefined) Object.defineProperty(node, key, d);
  }
}

// ── Nodes the adapter builds as plain objects ───────────────────

function _completeObjectNode(node, typescript, holder) {
  Object.defineProperty(node, "_completed", COMPLETED);
  const keys = nodeKeys(node.type, typescript);
  if (holder !== undefined && node.parent == null) node.parent = holder;
  for (const key of Object.keys(node)) {
    if (keys === null ? key.startsWith("_") : !keys.includes(key)) Object.defineProperty(node, key, HIDDEN);
  }
  if (keys === null) return;
  for (const key of keys) {
    if (key === "type") continue;
    const d = Object.getOwnPropertyDescriptor(node, key);
    if (d === undefined) {
      if (!(key in node)) {
        if (!OPTIONAL_KEYS.has(key)) Object.defineProperty(node, key, _plainKey(key));
      } else if (!OPTIONAL_KEYS.has(key) || node[key] !== undefined) {
        // Inherited, in the copy of an identifier or property for the shorthand `{ a }`.
        const original = Object.getPrototypeOf(node);
        Object.defineProperty(node, key, _completing({ get: () => original[key], set(v) { original[key] = v; } }, key, typescript));
      }
    } else if (d.get !== undefined) {
      Object.defineProperty(node, key, _completing(d, key, typescript));
    } else if (d.value !== null && typeof d.value === "object" && key !== "loc" && key !== "range") {
      let { value } = d;
      Object.defineProperty(node, key, _completing({ get: () => value, set: v => { value = v; } }, key, typescript));
    } else if (!d.enumerable) {
      Object.defineProperty(node, key, { enumerable: true });
    }
  }
}

function _complete(node, typescript, holder) {
  if (Object.hasOwn(node, "_cachedName")) _completeBufferNode(node, typescript);
  else _completeObjectNode(node, typescript, holder);
}

/** Give a node of `ast` the own enumerable keys it has in ESLint. Returns the node. */
function completeNode(node, ast) {
  // ts, tsx and dts (see LANG in index.js).
  const typescript = ast._lang === 1 || ast._lang === 3 || ast._lang === 4;
  return _completeValue(node, typescript);
}

/**
 * Return `visitors` with callbacks that receive completed nodes. The object is
 * new, because a rule may return the same one for every file. No callback has
 * more than three parameters (onCodePathSegmentLoop). `context` is reused for
 * the files of a run, and holds the current one.
 */
function completeVisitorNodes(visitors, context) {
  const wrapped = {};
  for (const key in visitors) {
    const callback = visitors[key];
    if (typeof callback !== "function") continue;
    const withCompletedNodes = function (a, b, c) {
      if (a?._completed !== true) completeNode(a, context._ast);
      if (b !== undefined) completeNode(b, context._ast);
      if (c !== undefined) completeNode(c, context._ast);
      return callback.call(this, a, b, c);
    };
    originalCallbacks.set(withCompletedNodes, callback);
    wrapped[key] = withCompletedNodes;
  }
  return wrapped;
}

const originalCallbacks = new WeakMap();

/** The rule's own callback, for a callback from completeVisitorNodes(). */
function originalCallback(callback) {
  return originalCallbacks.get(callback) ?? callback;
}

/** Set an internal property that rules must not see. */
function setHidden(node, key, value) {
  Object.defineProperty(node, key, { value, writable: true, enumerable: false, configurable: true });
}

module.exports = { nodeKeys, setHidden, completeNode, completeVisitorNodes, originalCallback };
