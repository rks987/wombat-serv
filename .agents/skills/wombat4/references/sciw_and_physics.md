# Scientific Wombat (`sciw.wh`), Exact Physics Algebras & Literate PDFs

Compile with `-I /path/to/wombat-sciw/wlib` and start your `.w` file with:
```wombat
%/include sciw.wh
```
(Inside `wombat-sciw/examples/`, relative `%/include ../wlib/sciw.wh` also works.)
`sciw.wh` enables Julia/Fortran-style operators (`+`, `-`, `*`, `/`, `\`, `^`, unary `-`,
`⋆`, `⊕`, `∧`, `∨`, `·`, `⌋`, `⌊`, `⊗`, `>>>`, `†`, `ᵀ`) with single-rounding repeating chains
while preserving `Type * Type`.

> **Critical Rules for `.w` Files Including `sciw.wh`:**
> 1. **Pre-bound symbols:** `sciw.wh` binds `e1, e2, e3, I3` (`VGA3`), `pi`, `e`, and lowercase SI units `m, kg, s, Hz, ...` (capital SI symbols live in `SI.N, SI.J, SI.K, SI.A, SI.V`). Do not re-declare `` `e1 ``, `` `m ``, or `` `s `` at top level!
> 2. **Untyped closures for AD & polymorphic math:** `deriv(f, x0)`, `gradFwd`, `revGrad`, etc. evaluate `f` on `DualVal` / tape values, **not** `Real`/`Float64`! Always write untyped closures `{ : \`x = $; (x ^ 3) + 2.0 * x }` (never `{ Real => Real : ... }`), and destructure multi-arg closures untyped `{ : (\`a, \`b) = $; ... }`.
> 3. **Boolean comparisons inside `allTrue([...])`:** Use `<?`, `>?`, `<=?`, `>=?`, `==` (core `<`/`>` are fail-or-left guards!).
> 4. **No scientific-notation float literals (`1e-12`):** Write `0.000001` or `mathPow(10.0, -12.0)`.

## 1. Dense/Sparse Linear Algebra, Tensors & Intervals (`linalg.wh`, `interval.wh`)

```wombat
`A = mat([[3.0, 1.0], [1.0, 2.0]]);
`b = vec([9.0, 8.0]);
`x = A \ b;                 # Linear solve A * x = b
`d = det(A);   `Ainv = inv(A);   `AT = Aᵀ;
`u = covec([1.0, 2.0]);
`dp = u * b;                # Natural dual pairing (down * up -> scalar)
`T = A ⊗ b;                 # Outer/tensor product
`c = einsum("ij,j->i", A, b);
```
- Decompositions & sparse Krylov: `trace`, `dot`, `norm`, `cholesky`, `qr`, `eigSym`, `svd`, `contract`, `raiseIdx`, `lowerIdx`, `SymTensor`, `AltTensor`, `sparseCSR`, `sparseFromDense`, `sparseToDense`, `sparseTranspose`, `spmv`, `cgSolve`, `bicgstabSolve`.
- Outward-rounded intervals: `ivMake`, `ivPoint`, `ivMid`, `ivRad`, `ivWidth`, `ivContains`, `ivSubset`, `ivHull`, `ivInter`.

## 2. Generalized Metric Spaces & Geometric Algebra (`space.wh`, `ga.wh`, `ga_ext.wh`)

```wombat
`rot = exp(-0.5 * (pi / 2.0) * (e1 ∧ e2));
`rotated = rot >>> e1;                    # Versor sandwich R * e1 * R^-1
`ok = norm(rotated - e2) <? 0.000001;
```
- Spaces & algebras: `VGA2`, `VGA3`, `STA`, `PGA2`, `PGA3`, `CGA3`, `Cl(p,q,r)`, exact $\mathbb{Q}[i]$ `ClC(p,q,r)` (`Cl11_1`, `STAC`), `sigSpace`, `diagSpace`, `metricSpace(G)`, `cgaNullSpace(n)`, `dualSpace`, `⊕`, `motherSpace`, `makeSpaceAlg`, `cgaNullPoint`.
- Ops & bridges: `*`, `∧`, `∨`, `·`, `⌋`, `⌊`, `>>>`, `†`, `⋆` (`hodge`), `scalar`, `grade`, `norm`, `exp`, `log`, `sqrt`, `sin`, `cos`, `factorize`, `toVec`, `fromVec`, `outermorphism`, `toMatrix`, `fromMatrix`, `multivectorToTensor`, `tensorToMultivector`, `simplex`, `boundary`, `coboundary`, `chainPair`.

## 3. AD, Levi-Civita Field $\mathcal{R}$, CAS, Exterior Calculus, ODEs, Torsors & SI Units

```wombat
# Forward-mode AD (closure MUST be untyped so DualVal flows through!):
`f = { : `x = $; (x ^ 3) + 2.0 * x };
`df3 = deriv(f, 3.0);                     # -> 29.0

# Affine Point/Disp Torsors + 7D SI Units (`Point - Point` is already a vector `Disp`; use `norm(disp)` directly!):
`disp = Point([4.0, 0.0, 0.0]) - Point([1.0, 0.0, 0.0]);
`vel  = (norm(disp) * m) / (1.0 * s);
`ke   = 0.5 * (4.0 * kg) * (vel ^ 2);
`keJ  = valueIn(ke, SI.J);                # -> 18.0
```
- `ad.wh`: `dual`, `deriv`, `gradFwd`, `jacobianFwd`; Levi-Civita `lcConst`, `lcTerm`, `lcEps`, `lcInf`, `lcCmp`, `lcCoeff`, `lcStdPart`, `lcDeriv`, `lcLimit`, `lcDiracDelta`; lenses (`lensCompose`, ...); reverse-mode `revValueAndGrad`, `revGrad`.
- `cas.wh`: `sym`, `symNum`, `symDiff`, `symSubst`, `symEval`, `symTaylor`, `symToLatex`.
- `extcalc.wh`: `partialDeriv`, `partialDeriv2`, `extDeriv`, `extDeriv2`, `vecDeriv`, `interiorProd`, `lieDeriv`, `codiff`, `hodgeLaplacian`.
- `ode.wh`: `rk4Stream`, `rk4Solve`, `rk45Solve`, `verletSolve`, `lieGroupRK4`.
- `torsor.wh` & `usq.wh`: `Point`/`Disp`, `lerp`, `TempC`/`toKelvin`, `Epoch`, 7D SI (`m`, `kg`, `s`, `SI.*`, `valueIn`), 11D `USQ` (`USQ.SI`, `USQ.Gaussian`, `USQ.Planck`, `usqConvert`, `usqCouplings`).

## 4. Differential Geometry, Principal Frame Bundles & Cartan GR (`manifold.wh`, `cartan.wh`)

- `makeChart`, `makeManifold`, `chartTransition`, `chartJacobian`, `pushforward`, `pullback1Form`, `metricAt`, `invMetricAt`, `sphereManifold`, `torusManifold`, `hyperbolicPlane`, `schwarzschildManifold`, `schwarzschildFrameBundle`.
- Curvature & Cartan frames: `christoffelAt`, `riemannAt`, `ricciAt`, `ricciScalarAt`, `einsteinAt`, `kretschmannAt`, `makeFrameBundle`, `coframeAt`, `cartanSpinConnection`, `cartanTorsionNorm`, `cartanCurvatureFrames`, `geodesicSolve`, `parallelTransport`, `tangentDot`.

## 5. Simplicial Complexes, DEC / FEEC & PDEs (`mesh.wh`, `pde.wh`)

- `makeTriMesh`, `gridMesh2D`, `periodicTorusMesh`, `icosphereMesh`, `annulusMesh`, `diskMesh`, `eulerChar`, `meshBettiNumbers`, `decD0`/`1`, `decStar0`/`1`/`2`, `decCodiff1`/`2`, `decLaplacian0`, `decHodgeDecompose`, `decPoissonSolve`, `decHeatSolve`, `decWaveSolve`, `decMaxwellSolve`, `decNavierStokes2D`.

## 6. Vector SVG Plotting, FFT, Exact-AD Optimization & HMC (`plot.wh`, `curves.wh`, `fft.wh`, `optim.wh`, `stats.wh`)

- Plotting & curves: `plotLines2D`, `plotCurveWithArrows2D`, `plotStream2D`, `plotMesh2D`, `plotLines3D`, `plotWireframe3D`, `plotMesh3D`, `plotStream3D`, `plotSurfaceStream3D`, `plotScene3D`, `plotGrid`, `savePlot`, `curveGeometry2D`, `bishopFrame3D`, `evalSurfaceDiffGeom`, `gaussLinkNumber`, `lieBracket2`/`3`, `daRiosEvolve`, `diskNeumannEigenmodes`, `naca4Airfoil`.
- FFT, optim & stats: `complexArr`, `fft`, `ifft`, `rfft`, `fftPowerSpectrum`, `fftConvolve`, `spectralDeriv`, `spectralBurgersSolve`, `fft2D`, `ifft2D`, `bisectRoot`, `brentRoot`, `newtonRoot1D`, `newtonSystem`, `bfgsMinimize`, `lbfgsMinimize`, `nelderMeadMinimize`, `levenbergMarquardt`, `rngNext`, `rngNormal`, `statMean`, `statVar`, `statStd`, `statErf`, `logGamma`, `normalPdf`/`Cdf`, `olsFit`, `mhSample`, `hmcSample`.

## 7. Spectral Frontiers, Exact Physics Algebras & Literate PDFs (`wombat-ui`)

- Complex LA & `BigFloat`: `cmat`, `ceye`, `cdiag`, `ctoeplitz`, `eigHerm`, `svdComplex`, `cmatOpNorm`, `cmatFuncHerm`, `cmatExpIHerm`, `cmatPowIHerm`, `cmatKron`, `cmatPartialTraceA`/`B`, `bf`, `bf256`, `bf512`, `bfPi`, `bfToStr`, `bfGaussLegendre`, `bfEigSym`, `bfLinSolve`.
- NCG, Quantum, Tropical, Cohomology, Zeta & SM: `twoPointTriple`, `koDim6FermionTriple`, `verifySpectralTriple`, `innerFluctuationReal`, `connesDistanceSpan`, `entropicSpectralAction`, `podlesSphereSpectrum`, `harperOperator`, `bellDensity`, `chshExpectation`, `schmidtDecompose`, `vonNeumannEntropy`, `gibbsState`, `modularFlow`, `connesCocycle`, `trop`, `tropMatMul`, `tropCharPoly`, `legendreTransform`, `hochschildB1`/`B2`, `chernConnesPair0Exact`, `fredholmCocycle1`/`2`, `connesWilsonPi`, `riemannPiExplicit`, `bfProlateFuchsLadder`, `bfWeilEvenSpectrum`, `makeSM32Triple`, `smDirac96AndAction`, `smSpectralActionRG`, `bfSeesawSpectrum`.
- Exact physics (`wlib/spec/{lie,sm,symbolic,octonion,e7}.wh`): `Cl11_1`, `im`, `comm`, `anticomm`, `conj`, `wittPair`, `spinorBasis`, `eigenval`, `BosonicString`, `Virasoro`, `STAC`, `octG2Derivations`, `octSU3Derivations`, `e7Roots`, `e7Branch3Gen`.
- Literate Wombat4 (`#% @title`, `@author`, `@date`, `@hide`/`@show`, `@eval`, `@verify`, `@table`, `@figure`, `@diagram`, `@{var}`):
  ```bash
  ../wombat-ui/build/wombat_ui -I ../wombat-ui/wlib -I ../wombat-sciw/wlib \
    literate ../wombat/wlib ../wombat/runtime path/to/paper.w path/to/paper.pdf
  ```
