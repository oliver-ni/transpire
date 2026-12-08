{
  lib,
  config,
  transpire,
  openApiSpec,
  ...
}:

let
  enable = openApiSpec != null;

  spec = builtins.fromJSON (builtins.readFile openApiSpec);

  containerImageType = lib.types.either lib.types.str transpire.imageType;

  # Definitions whose Nix type differs from the spec are marked with the vendor
  # extension `x-transpire-type`, which `defType` uses as-is.
  definitions = lib.recursiveUpdate spec.definitions {
    "io.k8s.api.core.v1.Container".properties.image.x-transpire-type = containerImageType;
    "io.k8s.api.core.v1.EphemeralContainer".properties.image.x-transpire-type = containerImageType;
    # This type recurses on itself, so it will cause a stack overflow.
    "io.k8s.apiextensions-apiserver.pkg.apis.apiextensions.v1.JSONSchemaProps".x-transpire-type =
      lib.types.attrs;
  };

  mkOptionNotRequired =
    { type, ... }@args:
    lib.mkOption (
      args
      // {
        type = lib.types.nullOr type;
        default = null;
      }
    );

  mkOptionMaybeRequired =
    required: args:
    let
      mkFn = if required then lib.mkOption else mkOptionNotRequired;
    in
    mkFn args;

  # Check if a definition is a Kubernetes list-map keyed by "name". These can
  # be represented as attribute sets for better ergonomics and mergeability.
  isNameIndexedList =
    self: def:
    (def.type or null) == "array"
    && (def.x-kubernetes-list-type or null) == "map"
    && (def.x-kubernetes-list-map-keys or null) == [ "name" ]
    && (
      let
        baseType = defType self def.items;
      in
      baseType ? getSubModules && baseType ? substSubModules
    );

  # Sort items by dependency depth, where dependencies are determined by
  # $(VAR_NAME) references in string `value` fields. This ensures that
  # env vars referencing other env vars via Kubernetes variable interpolation
  # are placed after the vars they reference. Items of equal depth keep the
  # order of the list they were defined in, and are otherwise sorted by name.
  sortByVarRefs =
    items:
    let
      itemsByName = builtins.listToAttrs (map (item: { name = item.name; value = item; }) items);

      extractRefs =
        str:
        let
          parts = builtins.split "\\$\\(([A-Za-z_][A-Za-z0-9_]*)\\)" str;
        in
        builtins.filter (ref: itemsByName ? ${ref}) (
          lib.concatMap (part: if builtins.isList part then part else [ ]) parts
        );

      getItemRefs =
        item:
        let
          v = item.value or null;
        in
        if builtins.isString v then extractRefs v else [ ];

      depthOf =
        name:
        let
          refs = getItemRefs itemsByName.${name};
        in
        if refs == [ ] then
          0
        else
          1 + builtins.foldl' (acc: ref: let d = depthOf ref; in if d > acc then d else acc) 0 refs;

      depths = builtins.listToAttrs (
        map (item: {
          name = item.name;
          value = depthOf item.name;
        }) items
      );
    in
    lib.sort (
      a: b:
      let
        da = depths.${a.name};
        db = depths.${b.name};
        ia = if a._index == null then builtins.length items else a._index;
        ib = if b._index == null then builtins.length items else b._index;
      in
      da < db || (da == db && (ia < ib || (ia == ib && a.name < b.name)))
    ) items;

  # OpenAPI arrays become lists in Nix. If the array is a Kubernetes list-map
  # keyed by "name", it becomes an attribute set for better ergonomics.
  # Lists are also accepted and coerced to attribute sets for compatibility
  # with raw manifests from Helm charts and kustomizations.
  arrayType =
    self: def:
    if isNameIndexedList self def then
      let
        baseType = defType self def.items;
        # Make `name` optional in the item type since it's provided by the key.
        # `_index` is the position of an item defined in a list, whose order
        # can be significant (e.g. `initContainers`).
        overrideModule =
          { name, ... }:
          {
            options._index = lib.mkOption {
              type = lib.mkOptionType {
                name = "index";
                merge =
                  loc: defs:
                  let
                    indices = builtins.filter (index: index != null) (map (def: def.value) defs);
                  in
                  if indices == [ ] then null else lib.foldl' lib.min (lib.head indices) indices;
              };
              default = null;
              internal = true;
            };
            config.name = lib.mkDefault name;
          };
        attrsType = lib.types.attrsOf (
          baseType.substSubModules (baseType.getSubModules ++ [ overrideModule ])
        );
      in
      lib.types.coercedTo (lib.types.listOf lib.types.attrs) (
        list:
        builtins.listToAttrs (
          lib.imap0 (index: item: {
            name = item.name;
            value = item // {
              _index = index;
            };
          }) list
        )
      ) attrsType
    else
      lib.types.listOf (defType self def.items);

  # If an OpenAPI object has properties, we define a submodule and recursively
  # call `defType` to convert each property definition into a Nix type.
  objectWithPropertiesType =
    self: def:
    lib.types.submodule {
      options =
        lib.mapAttrs
          # FIXME: The top-level `metadata` is populated by the config path, so we
          # make it not required, but this hack also makes nested `metadata` keys
          # not required. We should find a better way to handle this.
          (
            name: propDef:
            mkOptionMaybeRequired (name != "metadata" && builtins.elem name (def.required or [ ])) (
              {
                type = defType self propDef;
                description = propDef.description or name;
              }
              // lib.optionalAttrs (isNameIndexedList self propDef) {
                apply =
                  value:
                  if value == null then
                    null
                  else
                    map (item: removeAttrs item [ "_index" ]) (
                      sortByVarRefs (lib.mapAttrsToList (n: v: v // { name = n; }) value)
                    );
              }
            )
          )
          def.properties;
    };

  # If an OpenAPI object has additionalProperties, it becomes an attribute set.
  # Otherwise, we call `objectWithPropertiesType` to make a submodule.
  # TODO: Can we support BOTH properties AND additionalProperties?
  objectType =
    self: def:
    if def ? additionalProperties then
      lib.types.attrsOf (defType self def.additionalProperties)
    else if def ? properties then
      objectWithPropertiesType self def
    else
      lib.types.attrs;

  # Look up references in `self`, which is resolved by `lib.fix`.
  refType = self: ref: self.${lib.removePrefix "#/definitions/" ref};

  defType =
    self: def:
    let
      type = def.type;
      format = def.format or null;
    in
    if def ? x-transpire-type then
      def.x-transpire-type
    else if def ? "$ref" then
      refType self def."$ref"
    else if def ? type then
      if type == "string" then
        if format == "int-or-string" then lib.types.either lib.types.int lib.types.str else lib.types.str
      else if type == "integer" then
        if format == "int32" then lib.types.ints.s32 else lib.types.int
      else if type == "number" then
        lib.types.number
      else if type == "boolean" then
        lib.types.bool
      else if type == "array" then
        arrayType self def
      else if type == "object" then
        objectType self def
      else
        throw "Unsupported type: ${def.type}"
    else
      lib.types.anything;

  # Find the fixed point, which is the mapping from each definition name to its
  # converted Nix type. We use `lib.fix` to resolve references recursively.
  defTypes = lib.fix (self: lib.mapAttrs (name: defType self) definitions);

  # We only care about real resource definitions. These are the ones with POST
  # operations. Also, ensure we have x-kubernetes-group-version-kind.
  resourcePaths = lib.filterAttrs (
    name: path:
    path ? post
    && path.post.x-kubernetes-action == "post"
    && path.post ? x-kubernetes-group-version-kind
  ) spec.paths;

  resourceDefs = lib.mapAttrsToList (name: path: rec {
    apiVersion = lib.removePrefix "/" (
      with path.post.x-kubernetes-group-version-kind; "${group}/${version}"
    );
    name = path.post.x-kubernetes-group-version-kind.kind;
    value = mkResourceOption name (defType defTypes (builtins.head path.post.parameters).schema);
  }) resourcePaths;

  # This function makes Nix options with corresponding types.
  mkResourceOption =
    name: type:
    lib.mkOption {
      type = lib.types.attrsOf type;
      description = "${name} resources";
      default = { };
    };
in
if enable then
  {
    options.resources = (
      lib.mapAttrs (name: value: builtins.listToAttrs value) (
        builtins.groupBy (resource: resource.apiVersion) resourceDefs
      )
    );

    config.objects = config.resources;
  }
else
  lib.warn "No OpenAPI spec specified, type-checked `resources` option is turned off." { }
