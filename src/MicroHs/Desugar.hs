-- Copyright 2023 Lennart Augustsson
-- See LICENSE file for full license.
{-# OPTIONS_GHC -Wno-incomplete-uni-patterns -Wno-unused-imports -Wno-dodgy-imports #-}
module MicroHs.Desugar(
  JSKind(..), jsKind, jsAsync, repType,
  desugar,
  staticPtrsIdent,
  LDef, showLDefs,
  encodeInteger,
  quotePrim, splicePrim, hasSplice,
  lowUnit,
  ) where
import qualified Prelude(); import MHSPrelude
import Data.Char
import Data.Function
import Data.Integer(_integerToIntList)
import Data.List
import Data.Maybe
import Data.Ratio
import Debug.Trace

import MicroHs.EncodeData
import MicroHs.Expr
import MicroHs.Exp
import MicroHs.Flags
import MicroHs.Graph
import MicroHs.Ident
import MicroHs.List
import MicroHs.Names
import MicroHs.State as S
import MicroHs.TypeCheck
import Mhs.Text.PrettyPrint.HughesPJLiteClass(prettyShow)

type LDef = (Ident, Exp)

-- Pseudo primitives marking quotations and splices in desugared code.
quotePrim :: PrimOp
quotePrim = POther "$quote"
splicePrim :: PrimOp
splicePrim = POther "$splice"

-- Desugaring mode: inside a Low quotation (closure-free code) the desugarer
-- keeps the structure of the code: case expressions, constructors, lets and
-- recursive lets are marked with pseudo primitives (see MicroHs.Names), and
-- let bound expressions are never inlined.  MicroHs.Stage turns the marked
-- code into the representation of low code.
type Low = Bool
-- Type annotations of let bound variables, from the type checker.
type Anns = [(Ident, Exp)]

desugar :: Flags -> TModule [EDef] -> TModule [LDef]
desugar flags tm =
  let mn = tModuleName tm
      (ds, sds) = liftStatics $ concat $ zipWith (dsDef flags mn) [1..] (tBindingsOf tm)
      -- The static pointers of the module, see staticPtrsIdent.
      tbl | null sds = []
          | otherwise = [(staticPtrsIdent mn, encList [ Var i | (i, _) <- sds ])]
  in  setBindings tm $ map lazier $ checkDup $ ds ++ sds ++ tbl

-- StaticPointers (see lib/Mhs/StaticPtr.hs).
-- Move every 'static e' in the definitions of a module to a top level definition
--   f$staticN = _mkStaticPtr "M.f$staticN" e
-- where f is the definition with the static form, and N numbers the forms of f
-- in source order.  The name is how the pointer is found at runtime (the linker
-- puts all of them in Mhs.StaticPtr._staticPtrTables), so it must not depend on
-- anything but the source.
-- The type checker and the desugarer can copy an expression (e.g., a record update
-- of a type with several constructors, or the bindings an instance for several
-- classes shares), so a form is identified by the location of its 'static':
-- every copy is the same pointer, it belongs to the first definition it is in.
-- As in GHC, e may use variables that are let bound to closed expressions,
-- these expressions are substituted into e.
-- Returns the new definitions and the static pointers.
liftStatics :: [LDef] -> ([LDef], [LDef])
liftStatics ds | null fls  = (ds, [])
               | otherwise = (ds', nubBy ((==) `on` fst) $ concat sdss)
  where
    -- The locations of the static forms of each definition.
    fls = [ (f, l) | (f, e) <- ds, hasStatic e, l <- nub [ getSLoc s | s <- allVarsExp e, s == identStatic ] ]
    -- Most definitions have no static form, look for one without allocating.
    hasStatic (Var i) = i == identStatic
    hasStatic (App a b) = hasStatic a || hasStatic b
    hasStatic (Lam _ e) = hasStatic e
    hasStatic (Lit _) = False
    owned = nubBy ((==) `on` snd) fls
    names = [ (l, addIdentSuffix f (staticPtrSuffix ++ show n))
            | f <- fs
            , (n, l) <- zip [0::Int ..] $ sortBy (compare `on` lineCol) [ l | (f', l) <- owned, f' == f ] ]
    lineCol (SLoc _ l c) = (l, c)
    fs = nub (map fst fls)
    (ds', sdss) = unzip [ if f `elem` fs then let (e', sds) = go [] [] e [] in ((f, e'), reverse sds) else (d, [])
                        | d@(f, e) <- ds ]
    -- cs are the local variables bound to closed expressions, with these expressions,
    -- bs are the other local variables.
    go :: [(Ident, Exp)] -> [Ident] -> Exp -> [LDef] -> (Exp, [LDef])
    go cs bs (App (Var s) e) sds | s == identStatic =
      if any (`elem` bs) (freeVars e) then
        errorMessage (getSLoc s) "static: the expression is not closed, it uses a local variable or a constraint of the enclosing function"
      else
        let (e', sds') = go cs bs e sds
            i = fromMaybe impossible $ lookup (getSLoc s) names
            e'' = foldr (uncurry substExp) e' cs
        in  (Var i, (i, app2 (Var (mkIdent "Mhs.StaticPtr._mkStaticPtr")) (Lit (LStr (unIdent i))) e'') : sds')
    go _  _  (Var s) _ | s == identStatic = errorMessage (getSLoc s) "static: must be applied to an expression"
    go cs bs (App (Lam x b) r) sds =     -- let x = r in b
      let (r', sds') = go cs bs r sds
          cs' = filter ((/= x) . fst) cs
          (b', sds'') | any (`elem` bs) (freeVars r') = go cs' (x : bs) b sds'
                      | otherwise = go ((x, foldr (uncurry substExp) r' cs) : cs') (filter (/= x) bs) b sds'
      in  (App (Lam x b') r', sds'')
    go cs bs (App a b) sds = let (a', sds') = go cs bs a sds; (b', sds'') = go cs bs b sds' in (App a' b', sds'')
    go cs bs (Lam x e) sds = let (e', sds') = go (filter ((/= x) . fst) cs) (x : bs) e sds in (Lam x e', sds')
    go _  _  e         sds = (e, sds)

identStatic :: Ident
identStatic = mkIdent "Mhs.StaticPtr._static"

staticPtrSuffix :: String
staticPtrSuffix = "$static"

-- The definition M.$statics is the list of the static pointers of module M,
-- it only exists when M has static pointers.
-- No other definition can have this name.
staticPtrsIdent :: IdentModule -> Ident
staticPtrsIdent mn = qualIdent mn (mkIdent "$statics")

dsDef :: Flags -> IdentModule -> Int -> EDef -> [LDef]
dsDef flags mn ffiNo adef =
  case adef of
    Data _ cs _ ->
      let
        n = length cs
        dsConstr i (Constr _ ctx c _ ets) =
          let
            ss = (if null ctx then [] else [False]) ++
                 map fst (either id (map snd) ets)   -- strict flags
          in (qualIdent mn c, encConstr i n ss)
      in  zipWith dsConstr [0::Int ..] cs
    Newtype _ (Constr _ _ c _ _) _ -> [ (qualIdent mn c, Lit (LPrim PI)) ]
    Fcn f eqns -> [(f, wrapTick (useTicks flags) f $ dsEqns False (getSLoc f) eqns)]
    ForImp cc sf ie i at ->
      -- An explicit forall (as GHC allows) does not change the C type.
      let t = dropForall at
          imp = Lit $ mkForImp mn ffiNo cc sf ie i t
      in  case cc of
            Cjavascript | jsAsync sf (fromMaybe "" ie) -> [(i, jsAwait t imp)]
                        | jsIsWrapper (fromMaybe "" ie) -> [(i, jsWrapper t imp)]
            _                                          -> [(i, ccall t imp)]
    -- Foreign exports don't fit very well into the desugared syntax.
    -- We represent
    --   foreign export "foo" bar :: ty
    -- with
    --   foo = FE bar' ty'
    -- where bar' is the desugared expression for bar, and ty' is the C type
    -- (currently just a newtype of an EType).
    ForExp cc (Just s) e t ->  [(mkIdentSLoc l s, mkForExp (cc == Cjavascript) e' (CType t))]
      where l = getSLoc e
            e' = dsExpr False e
    Class ctx (c, _) _ bs ->
      let f = mkIdent "$f"
          meths :: [Ident]
          meths = [ qualIdent mn i | (Sign is _) <- bs, i <- is ]
          supers :: [Ident]
          supers = [ qualIdent mn $ mkSuperSel c i | i <- [1 .. length ctx] ]
          xs = [ mkIdent ("$x" ++ show j) | j <- [ 1 .. length ctx + length meths ] ]
      in  (qualIdent mn $ mkClassConstructor c, lams xs $ Lam f $ apps (Var f) (map Var xs)) :
          zipWith (\ i x -> (i, Lam f $ App (Var f) (lams xs $ Var x))) (supers ++ meths) xs
    _ -> []

-- An asynchronous JavaScript import (see jsAsync)
--   foreign import javascript [safe|interruptible] "code" f :: a1 -> ... -> an -> IO r
-- (also one without a safety annotation) is compiled (MicroHs.FFI) into a C function
-- that returns the Promise of the (async) JavaScript code as a JSVal.  Wrap it so that
-- the thread then waits for the Promise with the IO.jsawait primitive, which converts
-- the settled value to r (the kind number says how); Mhs.Wasm.Prim._jsAwaitResult
-- then returns it or throws a JSException:
--   ^f  -->  B^n (\ m -> m >>= IO.jsawait kind >>= _jsAwaitResult) ^f
-- i.e., \ x1 ... xn -> ^f x1 ... xn >>= IO.jsawait kind >>= _jsAwaitResult
jsAwait :: EType -> Exp -> Exp
jsAwait t f =
  case getArrows t of
    (as, EApp (EVar io) r) | io == identIO ->
      let m = mkIdent "$m"
          bind a = App (App (litPrim "IO.>>=") a)
          g = Lam m $ Var m `bind` App (litPrim "IO.jsawait") (Lit (LInt (jsAwaitKind r))) `bind` Var jsAwaitResult
      in  App (iterate (App (Lit (LPrim PB))) g !! length as) f
    _ -> errorMessage (getSLoc t) "foreign import javascript: only an unsafe (synchronous) import can return a type that is not IO"

-- A callback
--   foreign import javascript "wrapper [sync]" mk :: (JSVal -> ... -> IO r) -> IO JSVal
-- The runtime runs the Haskell function as an IO action, and making the callback is
-- one; MicroHs.FFI checks the rest of the type.
jsWrapper :: EType -> Exp -> Exp
jsWrapper t imp =
  case getArrows t of
    ([ft], EApp (EVar io) _) | io == identIO, (_, EApp (EVar io') _) <- getArrows ft, io' == identIO -> ccall t imp
    _ -> errorMessage (getSLoc t) "foreign import javascript \"wrapper\": the type must be (JSVal -> ... -> IO r) -> IO JSVal"

-- Is a JavaScript import asynchronous?  As in GHC's WebAssembly backend, an import
-- is asynchronous unless it is unsafe: safe, interruptible, and an import without a
-- safety annotation (which is safe, as in the Haskell report) are all asynchronous.
-- A "wrapper" import makes a callback; it runs no JavaScript code of its own.
jsAsync :: Safety -> String -> Bool
jsAsync sf s = sf /= Unsafe && not (jsIsWrapper s)

jsIsWrapper :: String -> Bool
jsIsWrapper s = s `elem` ["wrapper", "wrapper sync"]

-- Mhs.Builtin imports Mhs.Wasm.Prim, so this is always there.
jsAwaitResult :: Ident
jsAwaitResult = qualIdent (mkIdent "Mhs.Wasm.Prim") (mkIdent "_jsAwaitResult")

-- The kind number IO.jsawait gets: the constructor index of JSKind, which
-- mhs_js_settle in jsffi.c decodes (0 = JSVal, ..., 7 = ()).
jsAwaitKind :: EType -> Int
jsAwaitKind = fromEnum . jsKind . repType

-- Replace the newtypes for C types by the types that represent them
-- (the type checker keeps them, see cNewtypes).
repType :: EType -> EType
repType (EApp f a) = EApp (repType f) (repType a)
repType t@(EVar i) | Just (_, r) <- lookup (unIdent i) cNewtypes = EVar (mkIdentSLoc (getSLoc i) r)
                   | otherwise = t
repType t = t

-- Types allowed in 'foreign import javascript' (also used by MicroHs.FFI).
-- The order is the one mhs_js_settle in jsffi.c expects.
data JSKind = KJSVal | KInt | KWord | KBool | KDouble | KFloat | KPtr | KUnit
  deriving (Eq, Enum)

jsKind :: EType -> JSKind
jsKind (EApp (EVar ptr) _) | ptr == identPtr = KPtr
jsKind (EVar i) | Just k <- lookup (unIdent i) jsKinds = k
jsKind t = errorMessage (getSLoc t) $ "Not a valid JavaScript FFI type: " ++ showEType t

jsKinds :: [(String, JSKind)]
jsKinds =
  [ ("Primitives.JSVal",    KJSVal)
  , ("Data.Bool_Type.Bool", KBool)
  , ("Primitives.Int",      KInt)
  , ("Primitives.Word",     KWord)   -- also Char, which is a newtype of Word
  , ("Primitives.Double",   KDouble)
  , ("Primitives.Float",    KFloat)
  , ("()",                  KUnit)
  ]

-- Code for a 'foreign import'.
-- If the function is impure then wrap a performIO around the call.
ccall :: EType -> Exp -> Exp
ccall t f =
  case getArrows t of
    (_, EApp (EVar io) _) | io == identIO ->
      f
    (as, _) ->
      -- pure function, need a performIO.
      --   ^f  -->  \ x1 ... xn -> performIO (^f x1 ... xn)
      let xs = map (\ i -> mkIdent $ '_' : show i) [1..length as]
          perf = litPrim "IO.performIO"
          call = App perf $ apps f (map Var xs)
      in  foldr Lam call xs

wrapTick :: Bool -> Ident -> Exp -> Exp
wrapTick False _ ee = ee
wrapTick True  i ee = wrap ee
  where tick = Lit (LTick (unIdent i))
        wrap (Lam x e) = Lam x (wrap e)
        wrap e = App tick e
{- This kills the automagic specialization.
wrapTick True  i ee = wrap 0 ee
  where wrap n e = App (Lit (LTick (unIdent i ++ "-" ++ show (n::Int)))) e'
          where e' = case e of
                       Lam x a -> Lam x (wrap (n+1) a)
                       _ -> e
-}

dsBind :: Low -> Anns -> Ident -> EBind -> [LDef]
dsBind low anns v abind =
  case abind of
    -- Dictionaries (and type representations) are meta level values, also in low code.
    Fcn f eqns | isDictIdent f -> [(f, dsEqns False (getSLoc f) eqns)]
    Fcn f eqns -> [(f, dsEqns low (getSLoc f) eqns)]
    PatBind p e -> dsPatBind low anns v p e
    _ -> []

-- Desugaring ~p in case introduces PatBind, so we need to get rid of it again.
dsPatBind :: Low -> Anns -> Ident -> EPat -> Expr -> [LDef]
dsPatBind low _ v p e =
  let de = (v, dsExpr low e)
      ds = [ (i, dsExpr low (ECase (EVar v) [(p, oneAlt $ EVar i)])) | i <- patVars p ]
  in  de : ds

dsEqns :: Low -> SLoc -> [Eqn] -> Exp
dsEqns low loc eqns =
  case eqns of
    Eqn aps _ : _ ->
      let
        vs = allVarsBind $ Fcn (mkIdent "") eqns
        qs = take (length aps) $ newVars "$q" vs
        -- In low code keep the names of the variables of a single equation (they are reflected).
        xs = case eqns of
               [Eqn ps _] | low -> zipWith keepName ps qs
               _ -> qs
        keepName (EVar x) q | not (isDummyIdent x) && not (isConIdent x) && length (filter (isVarNamed x) aps) == 1 = x
                            | otherwise = q
        keepName _ q = q
        isVarNamed x (EVar y) = x == y
        isVarNamed _ _ = False
        mkArm (Eqn ps alts) =
          let ps' = map dsPat ps
          in  (ps', id, dsAlts low alts)
        ex = dsCaseExp low loc (vs ++ xs) (map Var xs) (map mkArm eqns)
        -- optCase recognizes encoded ifs; low code keeps its own structure.
        ex' = if low then ex else optCase ex
      in foldr Lam ex' xs
    _ -> eMatchErr low loc

dsAlts :: Low -> EAlts -> (Exp -> Exp)
dsAlts low (EAlts alts bs) = dsBinds low [] bs . dsAltsL low alts

dsAltsL :: Low -> [EAlt] -> (Exp -> Exp)
dsAltsL _   []                 dflt = dflt
dsAltsL low [([], e)]             _ = dsExpr low e  -- fast special case
dsAltsL low ((ss, rhs) : alts) dflt =
  let
    erest = dsAltsL low alts dflt
    x = newVar (allVarsExp erest)
  in if low then
       -- In low code the rest of the alternatives is a join point: a function.
       lowJoin x erest (dsExpr low $ dsAlt (EApp (EVar x) lowUnitExpr) ss rhs)
     else
       eLet False x erest (dsExpr low $ dsAlt (EVar x) ss rhs)

lowUnitExpr :: Expr
lowUnitExpr = tupleCon noSLoc 0

-- Bind a join point in low code:  let x = \ _ -> e in body
-- The strict semantics of low code must not evaluate e unless it is used.
lowJoin :: Ident -> Exp -> Exp -> Exp
lowJoin x _ body | x `notElem` freeVars body = body      -- an unused alternative (e.g. an impossible match failure)
lowJoin x e body =
  let u = newVar (allVarsExp e)
      lam = App (App (Lit (LPrim lowLamPrim)) (encList [Var (lowIdent "tUnit")])) (Lam u e)
  in  App (Lam x body) lam

dsAlt :: Expr -> [EStmt] -> Expr -> Expr
dsAlt _ [] rhs = rhs
dsAlt dflt (SBind p e : ss) rhs = ECase e [(p, EAlts [(ss, rhs)] []), (EVar dummyIdent, oneAlt dflt)]
dsAlt dflt (SThen (EVar i) : ss) rhs | isIdent "Data.Bool.otherwise" i = dsAlt dflt ss rhs
dsAlt dflt (SThen e   : ss) rhs = EIf e (dsAlt dflt ss rhs) dflt
dsAlt dflt (SLet bs   : ss) rhs = ELet bs (dsAlt dflt ss rhs)
dsAlt _    (SRec _ : _) _ = impossible

dsBinds :: Low -> Anns -> [EBind] -> Exp -> Exp
dsBinds _ _ [] ret = ret
{-
dsBinds ads@(PatBind (ELazy False p) e : ds) ret =
  -- Turn a strict let/where into a case.
  -- XXX This does no reordering of bindings.
  let rest = dsBinds ds ret
      used = allVarsExp ret ++ allVarsExpr (ELet ads (ETuple []))
  in  dsCaseExp (getSLoc p) used [dsExpr e] [([dsPat p], const rest)]
-}
dsBinds low anns ads ret =
  let
    avs = concatMap allVarsBind ads
    pvs = newVars "$p" avs
    mvs = newVars "$m" avs
    -- Only a pattern binding uses its identifier from pvs, and each one
    -- costs a pass over avs, so they are only made when needed.
    ds = concat $ zipWithLS (dsBind low anns) pvs ads
    node ie@(i, e) = (ie, i, freeVars e)
    gr = map node $ checkDup ds
    asccs = stronglyConnComp gr
    dicts = [ i | b@(Fcn i _) <- ads, isDictBind b ]
    loop _ [] = ret
    loop vs (AcyclicSCC (i, e) : sccs)
      | i `elem` dicts = substExp i e $ loop vs sccs
      | otherwise      = letE low anns i e $ loop vs sccs
    loop vs (CyclicSCC [(i, e)] : sccs) =
      case if low then (i, e) else lazier (i, e) of
        (i', e')
          | i' `elem` freeVars e' -> letRecE low anns i' e' $ loop vs sccs
          | otherwise -> letE low anns i' e' $ loop vs sccs
    loop vvs (CyclicSCC ies : sccs) =
      let (v:vs) = vvs in
      mutualRec low anns v ies (loop vs sccs)
  in loop mvs asccs

-- Is this the binding of a dictionary that is built from other dictionaries,
-- by selecting a superclass or a constraint in a tuple of constraints, or by
-- applying an instance?  E.g.,
--   dict$19 = (\ (_, $x) -> $x) adict$3
--   dict$23 = inst$Data.Eq.Eq@(Data.List_Type.[]@a) adict$4
-- The type checker binds a solved constraint where it is solved, often
-- inside a lambda.  As a let there, a method selection on it, e.g.,
-- (+) dict$19, would be redone at every call of the lambda.  So these
-- bindings are substituted, like variables: then (+) (sel adict$3) is free
-- in the lambda, and the translation to combinators shares it.  A dictionary
-- that is used in several places is then built once for each.
-- XXX A better way would be let floating: move each dictionary binding out
-- to where the variables it uses are bound.  That shares the dictionary
-- without building it once for every use.
isDictBind :: EBind -> Bool
isDictBind (Fcn i [Eqn [] (EAlts [([], ae)] [])]) = isPrefixIdent dictPrefixDollar i && dict ae
  where dict (EVar _) = True
        dict (EApp f e) = dfun f && dict e
        dict _ = False
        dfun (EVar s) = "$super" `isInfixOf` unIdent s || isPrefixIdent "inst$" s
        dfun (EApp f e) = dfun f && dict e
        dfun (ELam _ [Eqn [ETuple _] (EAlts [([], EVar _)] [])]) = True
        dfun _ = False
isDictBind _ = False

letE :: Low -> Anns -> Ident -> Exp -> Exp -> Exp
letE True anns i e b | Just t <- lookup i anns = apps (Lit (LPrim lowLetPrim)) [t, Lam i b, e]  -- $lowlet t (\ i -> b) e
letE low _ i e b = eLet low i e b          -- do some minor optimizations
             --App (Lam i b) e

-- Do a single recursive definition 'let i = e in b'
-- by 'let i = Y (\i.e) in b'
letRecE :: Low -> Anns -> Ident -> Exp -> Exp -> Exp
letRecE True anns i e b = lowLetRec anns [(i, e)] b
letRecE low _ i e b = letE low [] i (App (Lit (LPrim PY)) (Lam i e)) b

-- Recursive definitions in low code:
--   $lowletrec n [t1 .. tn] (\ x1 ... xn -> $lowrecbody e1 ... en body)
lowLetRec :: Anns -> [LDef] -> Exp -> Exp
lowLetRec anns ies body =
  let (is, es) = unzip ies
      ty i = fromMaybe (Lit (lPrim "$lowunknown")) (lookup i anns)
  in  apps (Lit (LPrim lowLetRecPrim)) [Lit (LInt (length is)), encList (map ty is), lams is (apps (Lit (LPrim lowRecBodyPrim)) (es ++ [body]))]

-- Do mutual recursion by tupling up all the definitions.
--  let f = ... g ...
--      g = ... f ...
--  in  body
-- turns into
--  letrec v =
--        let f = sel_0_2 v
--            g = sel_1_2 v
--        in  (... g ..., ... f ...)
--  in
--    let f = sel_0_2 v
--        g = sel_1_2 v
--    in  body
mutualRec :: Low -> Anns -> Ident -> [LDef] -> Exp -> Exp
mutualRec True anns _ ies body = lowLetRec anns ies body
mutualRec _ _ _ ies _ | length ies > maxFields =
  errorMessage (getSLoc (fst (head ies))) $
    "too many mutually recursive local definitions, " ++ show (length ies) ++ ", the maximum is " ++ show maxFields
mutualRec _ _ v ies body =
  let (is, es) = unzip ies
      n = length is
      ev = Var v
      one m i = letE False [] i (encTupleSel m n ev)
      bnds = foldr (.) id $ zipWith one [0..] is
  in  letRecE False [] v (bnds $ encTuple es) $
      bnds body

-- In case we are cross compiling for a 32 bit platform we don't want integers that are too big.
-- So we use the 32 bit bounds on the int encoding.
encodeInteger :: Integer -> Exp
encodeInteger i | -0x80000000 <= i && i <= 0x7fffffff  =
--  trace ("*** small integer " ++ show i) $
  App (Var (mkIdent "Data.Integer_Type._intToInteger")) (Lit (LInt (fromInteger i)))
                | otherwise =
--  trace ("*** large integer " ++ show i) $
  App (Var (mkIdent "Data.Integer._intListToInteger")) (encList (map (Lit . LInt) (_integerToIntList i)))

encodeRational :: Rational -> Exp
encodeRational r =
  App (App (Var (mkIdent "Data.Ratio_Type._mkRational")) (encodeInteger (numerator r))) (encodeInteger (denominator r))

dsExpr :: Low -> Expr -> Exp
dsExpr low aexpr =
  case aexpr of
    -- Change calls to error&undefined to include location
    EVar f | f == mkIdent "Control.Error.undefined" ->
      dsExpr low $ addLoc (mkIdentSLoc (getSLoc f) "Control.Error._undefinedLoc")
    EVar f | f == mkIdent "Control.Error.error" ->
      dsExpr low $ addLoc (mkIdentSLoc (getSLoc f) "Control.Error._errorLoc")

    EVar i -> Var i
    EApp (EApp (EVar app) (EListish (LCompr e stmts))) l | app == iapp ->
      dsExpr low $ dsCompr e stmts l
    -- Low code markers from the type checker.  The annotations are meta level code.
    EApp (EApp (ELit _ (LPrim p)) (EListish (LList anns))) (ELet ads e) | p == lowLetPrim ->
      dsBinds low [ (mkIdent n, dsExpr False a) | ETuple [ELit _ (LStr n), a] <- anns ] ads (dsExpr low e)
    EApp (EApp (ELit _ (LPrim p)) ann) e | p `elem` lowTypeMarkers ->
      App (App (Lit (LPrim p)) (dsExpr False ann)) (dsExpr low e)
    EApp f a -> App (dsExpr low f) (dsExpr low a)
    ELam l qs -> dsEqns low l qs
    ELit l (LExn s) -> Var (mkIdentSLoc l s)
    ELit _ (LChar c) | not low -> Lit (LInt (ord c))
    ELit _ (LInteger i) -> encodeInteger i
    ELit _ (LRat i) -> encodeRational i
    ELit _ l -> Lit l
    ECase e as -> dsCase low (getSLoc aexpr) e as
    ELet ads e -> dsBinds low [] ads (dsExpr low e)
    ETuple es | low -> apps (lowConExp (tupleCon (getSLoc aexpr) (length es))) (map (dsExpr low) es)
              | otherwise -> encTuple $ map (dsExpr low) es
    EIf e1 e2 e3 | low -> lowIf (dsExpr low e1) (dsExpr low e2) (dsExpr low e3)
                 | otherwise -> encIf (dsExpr low e1) (dsExpr low e2) (dsExpr low e3)
    EListish (LList es) | low -> dsExpr low $ foldr (EApp . EApp conCons) conNil es
                        | otherwise -> encList $ map (dsExpr low) es
    EListish (LCompr e stmts) -> dsExpr low $ dsCompr e stmts (EListish (LList []))
    -- Staging markers, interpreted by MicroHs.Stage.
    -- A quotation is desugared in the mode of its kind (Code or Low).
    EQuote (Just k) e | isLowKind k -> App (Lit (LPrim lowQuotePrim)) (dsExpr True e)
                      | otherwise   -> App (Lit (LPrim quotePrim)) (dsExpr False e)
    -- Low code spliced into object code (or a Code quotation) is converted to Code.
    ESplice (Just k) e | not low && isLowKind k -> App (Lit (LPrim splicePrim)) (App (Var (mkIdent "$Code.low")) (dsExpr False e))
                       | otherwise -> App (Lit (LPrim splicePrim)) (dsExpr False e)
    EQuote Nothing _ -> impossiblePP aexpr
    ESplice Nothing _ -> impossiblePP aexpr
    EStaged _ _ _ e -> dsExpr low e    -- should have been resolved by the type checker
    ECon _ | low -> lowConExp aexpr
    ECon c ->
        case getTupleConstr (conIdent c) of
          Just n ->
            let
              xs = [mkIdent ("x" ++ show i) | i <- [1 .. n] ]
              body = encTuple $ map Var xs
            in foldr Lam body xs
          Nothing -> Var (conIdent c)
    _ -> impossiblePP aexpr
  where addLoc i = EApp (EVar i) (ELit l (LStr (prettyShow l ++ ": "))) where l = getSLoc i
        iapp = mkIdent "Data.List_Type.++"

isLowKind :: EType -> Bool
isLowKind (EVar c) = c == identLow
isLowKind _ = False

-- A constructor in low code:  $lowcon "C" tag ncons arity newtype
lowConExp :: Expr -> Exp
lowConExp (ECon c) =
  let (i, tag, n, ar, nt) =
        case c of
          ConData cti ci _ ->
            case lookup ci cti of
              Just a -> (ci, length (takeWhile ((/= ci) . fst) cti), length cti, a, 0)
              Nothing -> impossible
          ConNew ci _ -> (ci, 0, 1, 1, 1)
          ConSyn{} -> impossible
  in  apps (Lit (LPrim lowConPrim)) [Lit (LStr (unIdent i)), Lit (LInt tag), Lit (LInt n), Lit (LInt ar), Lit (LInt nt)]
lowConExp e = impossiblePP e

-- The unit value in low code.
lowUnit :: Exp
lowUnit = lowConExp (tupleCon noSLoc 0)

-- if in low code: a case on Bool.
lowIf :: Exp -> Exp -> Exp -> Exp
lowIf c t e =
  let cti = [(identFalse, 0), (identTrue, 0)]
  in  lowCase c [(SPat (ConData cti identFalse []) [], e), (SPat (ConData cti identTrue []) [], t)] (lowFail "if")

identFalse, identTrue :: Ident
identFalse = mkIdent "Data.Bool_Type.False"
identTrue = mkIdent "Data.Bool_Type.True"

-- A case in low code:
--   $lowcase x ($lowcons "C1" a1 ... "Cn" an) k alt1 ... altk dflt
-- where the alternatives are   $lowalt "Ci" i (\ x1 ... xai -> e)
lowCase :: Exp -> [(SPat, Exp)] -> Exp -> Exp
lowCase var pes dflt =
  case pes of
    (SPat (ConData cti _ _) _, _) : _ ->
      let cons = apps (Lit (LPrim lowConsPrim)) (Lit (LInt 0) : concat [ [Lit (LStr (unIdent c)), Lit (LInt a)] | (c, a) <- cti ])
          alt (SPat (ConData _ c _) xs, e) =
            apps (Lit (LPrim lowAltPrim)) [Lit (LStr (unIdent c)), Lit (LInt (length (takeWhile ((/= c) . fst) cti))), lams xs e]
          alt _ = impossible
      in  apps (Lit (LPrim lowCasePrim)) (var : cons : Lit (LInt (length pes)) : map alt pes ++ [dflt])
    (SPat (ConNew c _) [x], e) : _ ->
      let cons = apps (Lit (LPrim lowConsPrim)) [Lit (LInt 1), Lit (LStr (unIdent c)), Lit (LInt 1)]
          alt = apps (Lit (LPrim lowAltPrim)) [Lit (LStr (unIdent c)), Lit (LInt 0), Lam x e]
      in  apps (Lit (LPrim lowCasePrim)) [var, cons, Lit (LInt 1), alt, dflt]
    _ -> impossible

-- A failed pattern match in low code.
lowFail :: String -> Exp
lowFail msg = App (Lit (LPrim lowFailPrim)) (Lit (LStr msg))

dsCompr :: Expr -> [EStmt] -> Expr -> Expr
dsCompr e [] l = EApp (EApp conCons e) l
dsCompr e (SThen c : ss) l = EIf c (dsCompr e ss l) l
dsCompr e (SLet ds : ss) l = ELet ds (dsCompr e ss l)
-- Special case for the idiom [ ... | ..., p <- [x], ... ].  This is a little more efficient.
dsCompr e (SBind p (EListish (LList [x])) : ss) l = ECase x [(p, oneAlt $ dsCompr e ss l), (EVar dummyIdent, oneAlt l)]
dsCompr e xss@(SBind p g : ss) l = ELet [hdef] (EApp eh g)
  where
    hdef = Fcn h [eqn1, eqn2, eqn3]
    eqn1 = eEqn [conNil] l
    eqn2 = eEqn [EApp (EApp conCons p) vs] (dsCompr e ss (EApp eh vs))
    eqn3 = eEqn [EApp (EApp conCons u) vs]               (EApp eh vs)
    u = EVar dummyIdent
    h = head $ newVars "$h" allVs
    eh = EVar h
    vs = EVar $ head $ newVars "$vs" allVs
    allVs = allVarsExpr (EListish (LCompr (ETuple [e,l]) xss))  -- all used identifiers
dsCompr _ (SRec _ : _) _ = impossible

-- Handle special syntax for lists and tuples.
dsPat :: HasCallStack =>
         EPat -> EPat
dsPat apat =
  case apat of
    EVar _ -> apat
    ECon _ -> apat
    EApp f a -> EApp (dsPat f) (dsPat a)
    EListish (LList ps) -> dsPat $ foldr (EApp . EApp conCons) conNil ps
    ETuple ps -> dsPat $ foldl EApp (tupleCon (getSLoc apat) (length ps)) ps
    EAt i p -> EAt i (dsPat p)
    ELit loc (LStr cs) | length cs < 2 -> dsPat (EListish (LList (map (ELit loc . LChar) cs)))
    ELit _ _ -> apat
    ENegApp _ -> apat
    EViewPat e p -> EViewPat e (dsPat p)
    ELazy b pat -> ELazy b (dsPat pat)
    _ -> impossible

-- The identifiers s1, s2, ... that are not in is.
-- Only the identifiers that start with s can be one of them, so the others
-- are dropped first.  Otherwise each new identifier is compared with all
-- of is, which is quadratic when there are many, as in dsBinds.
newVars :: String -> [Ident] -> [Ident]
newVars s is = deleteAllsBy (==) [ mkIdent (s ++ show i) | i <- [1::Int ..] ] (filter (isPrefixIdent s) is)

newVar :: [Ident] -> Ident
newVar = head . newVars "$v"

-- Like zipWith, but lazy in the first list: its spine is only evaluated
-- as far as the elements that are used.  The first list must be at least
-- as long as the second.
-- XXX This should be moved to a module with list functions.
zipWithLS :: forall a b c . (a -> b -> c) -> [a] -> [b] -> [c]
zipWithLS _ _ [] = []
zipWithLS f ~(x : xs) (y : ys) = f x y : zipWithLS f xs ys

showLDefs :: [LDef] -> String
showLDefs = unlines . map showLDef

showLDef :: LDef -> String
showLDef a =
  case a of
    (i, e) -> showIdent i ++ " = " ++ prettyShow e

----------------

dsCase :: HasCallStack => Low -> SLoc -> Expr -> [ECaseArm] -> Exp
dsCase low loc ae as =
  dsCaseExp low loc usedVars [dsExpr low ae] (map mkArm as)
  where
    usedVars = allVarsExpr (ECase ae as)
    mkArm :: ECaseArm -> Arm
    mkArm (p, alts) =
      let p' = dsPat p
      in  ([p'], id, dsAlts low alts)

type MState = [Ident]  -- supply of unused variables.

type M a = State MState a
type Arm = ([EPat], Exp -> Exp, Exp -> Exp)  -- Patterns, a substitution,
                                             -- and a function that expects the default (which might be ignored).
type Matrix = [Arm]

newIdents :: Int -> M [Ident]
newIdents n = do
  is <- get
  put (drop n is)
  return (take n is)

newIdent :: M Ident
newIdent = do
  is <- get
  put (tail is)
  return (head is)

dsCaseExp :: HasCallStack => Low -> SLoc -> [Ident] -> [Exp] -> Matrix -> Exp
dsCaseExp low loc used ss mtrx =
  let
    supply = newVars "$x" used
    ds xs aes =
      case aes of
        []   -> dsMatrixL low (eMatchErr low loc) (reverse xs) mtrx
        e:es -> letBind low (return e) $ \ x -> ds (x:xs) es
  in evalState (ds [] ss) supply

-- Handle lazy and strict bindings
dsMatrixL :: HasCallStack =>
             Low -> Exp -> [Exp] -> Matrix -> M Exp
dsMatrixL low dflt is arms = dsMatrix low dflt is (map (dsLazy low) arms)

dsLazy :: Low -> Arm -> Arm
dsLazy low (ps, sub, rhs) =
  -- Accumulate lazy bindings and strict bindings
  let ((_, rbs, ris), ps') = mapAccumL lazy (1, [], []) ps
      lazy :: (Int, [EBind], [Exp]) -> EPat -> ((Int, [EBind], [Exp]), EPat)
      lazy s@(n, bs, is) ap =
        case ap of
          ELazy False p'@(EVar i) | not (isDummyIdent i)        -- XXX !_ doesn't work
                                  -> ((n, bs, Var i : is), p')
          ELazy False p'          -> lazy (n, bs, is) p'        -- ignore ! on non-variables for now
          ELazy True  p'          -> ((n+1, b:bs, is), EVar v)
            where v = mkIdent ("~" ++ show n)
                  b = PatBind p' (EVar v)
          EVar _                  -> (s, ap)
          EViewPat e p            -> (s', EViewPat e p') where (s', p')  = lazy s p
          ECon _                  -> (s, ap)
          EApp p1 p2              -> (s'', EApp p1' p2') where (s', p1') = lazy s p1; (s'', p2') = lazy s' p2
          EAt i p                 -> (s', EAt i p')      where (s', p')  = lazy s p
          _                       -> impossible
  in  (ps', sub, \ d -> dsBinds low [] (reverse rbs) $ foldr eSeq (rhs d) (reverse ris))

eSeq :: Exp -> Exp -> Exp
eSeq e1 e2 = App (App (litPrim "seq") e1) e2

-- XXX quadratic.  but only used for short lists
groupEq :: forall a . (a -> a -> Bool) -> [a] -> [[a]]
groupEq eq axs =
  case axs of
    [] -> []
    x:xs ->
      case partition (eq x) xs of
        (es, ns) -> (x:es) : groupEq eq ns

-- Desugar a pattern matrix.
-- The input is a (usually identifier) vector e1, ..., en
-- and patterns matrix p11, ..., p1n   -> e1
--                     p21, ..., p2n
--                     pm1, ..., pmn   -> em
-- Note that the RHSs are of type Exp.
dsMatrix :: HasCallStack =>
            Low -> Exp -> [Exp] -> Matrix -> M Exp
--dsMatrix dflt is aarms | trace (show (dflt, is)) False = undefined
dsMatrix _   dflt _ [] = return dflt
dsMatrix _   dflt []         aarms =
  -- We can have several arms if there are guards.
  -- Combine them in order.
  return $ foldr (\ (_, sub, rhs) -> sub . rhs) dflt aarms
dsMatrix low dflt iis@(i:is) aarms@(aarm : _) =
  case leftMost aarm of
    EVar _ -> do
      -- Find all variables, substitute with i, and proceed
      let (vars, nvars) = span (isPVar . leftMost) aarms
          vars' = map (sub . unAt i) vars
          sub (EVar x : ps, sb, rhs) = (ps, substAlpha x i . sb, rhs)
          sub _ = impossible
      letBindJoin low (dsMatrix low dflt iis nvars) $ \ drest ->
        dsMatrix low drest is vars'
    -- Collect identical transformations, do the transformation and proceed.
    EViewPat e _ -> do
      let e' = case unAt i aarm of (_, sub, _) -> sub (dsExpr low e)
      let (views, nviews) = span (isPView e') (map (unAt i) aarms)
      letBindJoin low (dsMatrix low dflt iis nviews) $ \ drest ->
        letBind low (return $ App e' i) $ \ vi -> do
        let views' = map unview views
            unview (EViewPat _ p:ps, sub, rhs) = (p:ps, sub, rhs)
            unview _ = impossible
        dsMatrix low drest (vi:is) views'

    -- Collect all constructors, group identical ones.
    _ -> do             -- must be ECon/EApp
      let
        (cons, ncons) = span (isPCon . leftMost) aarms
      letBindJoin low (dsMatrix low dflt iis ncons) $ \ drest -> do
        let
          idOf (p:_, _, _) = pConOf p
          idOf _ = impossible
          grps = groupEq (on (==) idOf) $ map (unAt i) cons
          oneGroup grp = do
            let
              con = pConOf $ leftMost $ head grp
            xs' <- newIdents (conArity con)
            let
              -- In low code, keep the names of the pattern variables (for the generated code).
              xs | low = zipWith hint xs' (transpose [ pArgs (skipEAt p) | (p : _, _, _) <- grp ])
                 | otherwise = xs'
              hint x ps = case [ y | p <- ps, y <- patName p, not (isDummyIdent y) ] of
                            y : _ -> mkIdent (unIdent y ++ unIdent x)
                            [] -> x
              one (p : ps, sub, e) = (pArgs p ++ ps, sub, e)
              one _ = impossible
            cexp <- dsMatrix low drest (map Var xs ++ is) (map one grp)
            return (SPat con xs, cexp)
        narms <- mapM oneGroup grps
        return $ mkCase low i narms drest
  where
    leftMost (p:_, _, _) = skipEAt p  -- pattern in first column
    leftMost _ = impossible
    skipEAt (EAt _ p) = skipEAt p
    skipEAt p = p
    patName (EVar y) = [y]
    patName (EAt y _) = [y]
    patName _ = []
    isPCon (EVar _) = False
    isPCon (EViewPat _ _) = False
    isPCon _ = True
    isPVar (EVar _) = True
    isPVar _ = False
    isPView :: Exp -> Arm -> Bool
    isPView e (EViewPat ee _:_, sub, _) = e == sub (dsExpr low ee)
    isPView _ _ = False

unAt :: Exp{-Ident-} -> Arm -> Arm
unAt ii (EAt x p : ps, sub, rhs) = unAt ii (p:ps, substAlpha x ii . sub, rhs)
unAt _ arm = arm

mkCase :: Low -> Exp -> [(SPat, Exp)] -> Exp -> Exp
mkCase low var pes dflt =
  --trace ("mkCase " ++ show pes) $
  case pes of
    [] -> dflt
    _ | low -> lowCase var pes dflt
    [(SPat (ConNew _ _) [x], arhs)] -> eLet low x var arhs
    _ -> encCase var pes dflt

eMatchErr :: Low -> SLoc -> Exp
eMatchErr True loc = lowFail (prettyShow loc)
eMatchErr _ loc =
  let exn = mkIdentSLoc loc "Control.Exception.Internal.patternMatchFail"
      msg = LStr $ prettyShow loc
  in  App (Var exn) (Lit msg)

-- If the first expression isn't a variable/literal, then use
-- a let binding and pass variable to f.
letBind :: Low -> M Exp -> (Exp -> M Exp) -> M Exp
letBind low me f = do
  e <- me
  if cheap e then
    f e
   else do
    x <- newIdent
    r <- f (Var x)
    return $ eLet low x e r

-- Like letBind, but for the default alternatives of a match (join points).
-- In low code these must be functions, so that the (strict) code does
-- not evaluate the alternative unless it is needed.
letBindJoin :: Low -> M Exp -> (Exp -> M Exp) -> M Exp
letBindJoin False me f = letBind False me f
letBindJoin True me f = do
  e <- me
  if cheap e then
    f e
   else do
    x <- newIdent
    r <- f (App (Var x) lowUnit)
    return $ lowJoin x e r

cheap :: Exp -> Bool
cheap ae =
  case ae of
    Var _ -> True
    Lit (LInt _) -> True
--    Lit _ -> True  -- inlining all literals can reduce sharing
    _ -> False

-- Count occurrences of i in b, treating any occurrence inside a lambda
-- as >= 2 so non-cheap let-bindings are never substituted under a lambda
-- (which would lose sharing across recursive loops and higher-order calls;
-- see Note on Z/B'/C'B in MicroHs.Abstract). Stops early once count >= 2.
occInExp :: Ident -> Exp -> Int
occInExp i = go False 0
  where
    go _  n _         | n >= 2    = n
    go ul n (Var j)   | i == j    = if ul then 2 else n + 1
                      | otherwise = n
    go _  n (Lit _)               = n
    go ul n (App f a)             = go ul (go ul n f) a
    go _  n (Lam j e) | i == j    = n
                      | otherwise = go True n e

eLet :: Low -> Ident -> Exp -> Exp -> Exp
eLet _ i e b | cheap e = substExp i e b    -- always inline variables and literals
eLet low i e b =
  if i == dummyIdent then
    b
  else
    case b of
      Var j | i == j -> e
      _ ->
        case occInExp i b of
          0 -> b                -- no occurrences, no need to bind
          -- Single occurrence outside any lambda: safe to substitute.
          -- But not when the body contains a splice: the variable may be quoted
          -- inside the splice, and the code generated by the splice can use it
          -- any number of times (this is what let insertion relies on).
          -- Not in low code either: a let is evaluated once, and before its body.
          -- (Except for dictionaries, which are meta level values.)
          1 | not (hasSplice b), not low || isDict i -> substExp i e b
          _ | low && isDict i -> substExp i e b
          _ -> App (Lam i b) e  -- keep as beta redex to preserve sharing
  where isDict = isDictIdent

isDictIdent :: Ident -> Bool
isDictIdent j = dictPrefixDollar `isPrefixOf` unIdent j

-- Does the expression contain a splice?
hasSplice :: Exp -> Bool
hasSplice (Lit (LPrim p)) = p == splicePrim
hasSplice (App f a) = hasSplice f || hasSplice a
hasSplice (Lam _ e) = hasSplice e
hasSplice _ = False

-- Change from x to y inside e.
substAlpha :: Ident -> Exp -> Exp -> Exp
substAlpha x y e =
  if x == dummyIdent then
    e
  else
    substExp x y e

pConOf :: HasCallStack =>
          EPat -> Con
pConOf apat =
  case apat of
    ECon c -> c
    EAt _ p -> pConOf p
    EApp p _ -> pConOf p
    _ -> impossiblePP apat

pArgs :: EPat -> [EPat]
pArgs apat =
  case apat of
    ECon _ -> []
    EApp f a -> pArgs f ++ [a]
    ELit _ _ -> []
    _ -> impossible

getDups :: (Ord a) => [a] -> [[a]]
getDups = filter ((> 1) . length) . groupSort

checkDup :: [LDef] -> [LDef]
checkDup ds =
  case getDups $ filter (/= dummyIdent) $ map fst ds of
    [] -> ds
    (i1:_i2:_) : _ ->
      errorMessage (getSLoc i1) $ "duplicate definition " ++ showIdent i1
        -- XXX mysteriously the location for i2 is the same as i1
        -- ++ ", also at " ++ showSLoc (getSLoc i2)
    _ -> error "checkDup"

-- Make recursive definitions lazier.
-- The idea is that we have
--  f x y = ... (f x) ...
-- we turn this into
--  f x = letrec f' y = ... f' ... in f'
-- thus avoiding the extra argument passing.
-- This gives a small speedup with overloading.
lazier :: LDef -> LDef
lazier def@(fcn, l@(Lam _ _)) =
  let fcn' = addIdentSuffix fcn "@"
      vfcn' = Var fcn'
      args :: Exp -> (Exp, [Ident])
      args (Lam x b) = -- (x:) <$> args b
        let (e, xs) = args b
        in  (e, x:xs)
      args e = (e, [])
      (body, as) = args l
      -- Find min # of args that are unchanged in a recursive call.
      -- Here 0 == no recursive calls seen (or only 0-matched calls seen).
      -- We ignore recursive calls with 0 matched args.
      minn :: Int -> Int -> Int
      minn 0 b = b
      minn a 0 = a
      minn a b = min a b
      minMatch :: [Ident] -> Exp -> Int
      minMatch _ (Lam i _) | i == fcn || i `elem` as = 0   -- name capture, so ignore matches
      minMatch _ (Lam _ e) = minMatch [] e
      minMatch vs (App f (Var v)) = minMatch (v:vs) f
      minMatch _ (App f a) = minMatch [] f `minn` minMatch [] a
      minMatch [] (Var _) = 0
      minMatch vs (Var v) | v == fcn = length (takeWhile id (zipWith (==) vs as))
      minMatch _ _ = 0
      arity = minMatch [] body
      (drops, keeps) = splitAt arity as
      -- reverse n-ary apply
      app :: [Ident] -> Exp -> Exp
      app vs e = apps e (map Var vs)
      -- Replace n recursive args with call to vfcn'
      repl :: [Ident] -> Exp -> Exp
      repl vs (Lam i e)
        | i == fcn || i `elem` drops = app vs $ Lam i e
        | otherwise                  = app vs $ Lam i $ repl [] e
      repl vs (App f (Var v)) = repl (v:vs) f
      repl vs (App f a) = app vs $ App (repl [] f) (repl [] a)
      repl [] (Var v) = Var v
      repl vs (Var v)
        | v == fcn && take arity vs == drops = app (drop arity vs) vfcn'
      repl vs e = app vs e
  in  if arity > 0
      then (fcn, lams drops $ letRecE False [] fcn' (lams keeps (repl [] body)) vfcn')
      else def
lazier def = def

---------

-- "[static] [name.h] [&] [expr]"
-- "[static] [name.h] value [expr]"
-- "dynamic"
-- "wrapper"
-- When the calling convention is ccall the 'expr' has to be a name,
-- with capi it can be any C expression.
-- A call of a C function can take a long time, so it can be made on another OS
-- thread (ImpThread) while the other Haskell threads run, unless the import is
-- marked unsafe.  As in the Haskell report, an import without a safety annotation
-- is safe (the parser says so).  Handing a call over costs much more than a short
-- call, so the imports of the libraries are marked unsafe.
parseImpEnt :: SLoc -> CallConv -> Safety -> String -> String -> ImpEnt
parseImpEnt _ Cjavascript sf _ s = ImpJS sf s
parseImpEnt loc _cc sf ui s =
  case words s of
    ["dynamic"] -> thread ImpDynamic
    ["wrapper"] -> ImpWrapper
    "static" : r -> rest [] r
    r            -> rest [] r
 where rest incs (inc : r) | ".h" `isSuffixOf` inc = rest  (incs ++ [inc])  r
       rest incs r                                 = rest' (ImpStatic incs) r
       rest' c ("&"     : r) = rest'' (c IPtr) r
       rest' c ['&'     : r] = rest'' (c IPtr) [r]
       rest' c ("value" : r) = rest'' (c IValue) [unwords r]
       rest' c r             = rest'' (thread . c IFunc) r
       rest'' c [] = c ui
       rest'' c [n] = c n
       rest'' _ _ = badForImp loc
       thread ie | sf == Unsafe = ie
                 | otherwise    = ImpThread ie

badForImp :: SLoc -> a
badForImp loc = errorMessage loc "bad foreign import"

mkForImp :: IdentModule -> Int -> CallConv -> Safety -> Maybe String -> Ident -> EType -> Lit
mkForImp _ _ Cjavascript _ Nothing i _ = badForImp (getSLoc i)
mkForImp mn no cc sf ms i ty =
  let cty = CType ty
      loc = getSLoc i
      ui  = unIdent (unQualIdent i)
      isValidC (c:cs) = isAlpha c && all (\ d -> isAlphaNum d || d == '_') cs
      isValidC _ = False
      impent = parseImpEnt loc cc sf ui $ fromMaybe "" ms
      -- The number is only unique within a module, so qualify it with the module name.
      -- It comes first, so the name cannot be a C identifier, which isValidC names are.
      fno = show no ++ "_" ++ map (\ c -> if isAlphaNum c then c else '_') (unIdent mn)
      cid =
        case impent of
          ImpStatic _ _ n | isValidC n -> n
          ImpThread (ImpStatic _ _ n) | isValidC n -> n
          _ -> fno
  in  LForImp mn impent cid cty

-- Pattern matching against a number of Int/Char constants, e.g.
--  case e of 1->2; 2->3; 3->4; _->5
-- make each match turn into view pattern  ((1 ==) -> True) -> 2; ((2 ==) -> True) -> 3 etc.
-- This is quite slow when there are many case arms.
-- Recognize this case and turn it into a binary search instead.
-- Sadly, it only works for Char/Int/Word in this simple version.
optCase :: Exp -> Exp
optCase ae = opt [] ae
  where opt arms e | Just (eq, texp, fexp) <- getEncIf e
                   , Just (var, lit) <- getEqExp eq = opt ((var, (lit, texp)) : arms) fexp
        opt arms@((var, _):_) dflt | length arms >= binLimit && all ((var ==) . fst) arms
                                   , let kes = sortBy (compare `on` fst) (map snd arms)
                                   , length kes == length (groupBy ((==) `on` fst) kes)  -- no duplicated labels
                                   = tree var kes dflt
        opt _ _ = ae

        getEqExp (App (App (App (Var sel) (Var dict)) (Lit (LInt lit))) var@(Var _))
          |  unIdent sel  == "Data.Eq.=="
          && (unIdent dict == "inst$Data.Eq.Eq@Primitives.Char" ||
              unIdent dict == "inst$Data.Eq.Eq@Primitives.Int" ||
              unIdent dict == "inst$Data.Eq.Eq@Primitives.Word")
          = Just (var, lit)
        getEqExp _ = Nothing

        tree var kes dflt | l < binLimit = linear var kes dflt
                      | otherwise =
                        case splitAt (l `quot` 2) kes of
                          (lo, hi@((k,_):_)) -> encIf (gtInt k var) (tree var lo dflt) (tree var hi dflt)
                          _ -> undefined
                      where l = length kes
        linear _ [] dflt = dflt
        linear var ((k, rhs):kes) dflt = encIf (eqInt k var) rhs (linear var kes dflt)

        eqInt :: Int -> Exp -> Exp
        eqInt i x = app2 (litPrim "==") (Lit (LInt i)) x
        gtInt :: Int -> Exp -> Exp
        gtInt i x = app2 (litPrim ">") (Lit (LInt i)) x

-- Switch to binary search with >= binLimit arms
-- Experimentally, this seems to be the sweet spot.
binLimit :: Int
binLimit = 7
