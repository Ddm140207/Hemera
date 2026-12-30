# Genera

**Genera** is the working fork name for this repository. It is a direct GitHub fork of
[`anomalyco/blood`](https://github.com/anomalyco/blood) and stays connected to Blood as
its upstream so compiler/runtime updates can be pulled and merged directly.

- Upstream (Blood): `https://github.com/anomalyco/blood.git`
- Fork (Genera): `https://github.com/Ddm140207/Genera.git`
- Fork parent: `anomalyco/blood` (GitHub fork network)

The `dev` branch tracks the Blood fork with Genera-specific notes, while the
`hemera` branch hosts the Hemera persistent actor runtime built with Blood.

Sync with upstream Blood:

```bash
git remote add upstream https://github.com/anomalyco/blood.git   # if not present
git fetch upstream
git merge upstream/dev
```
