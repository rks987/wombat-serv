%/include serv/core.wh
%^secure
%/include LAWS.wh

# examples/serv_core_laws/PROOF.w -- Verified Pure Core Contract (`wlib/serv/core.wh`)
# Run: ../wombat/build/wombat_c -I wlib verify-laws --secure ../wombat/wlib examples/serv_core_laws

`proofSeqMonotonic : SeqMonotonic% = omega;
`proofPatchLenNonNeg : PatchLenNonNeg% = omega;

`proofDisjointSessionSym : DisjointSessionSym% =
  toForAll% { Assignable(Nat)`s1 * Assignable(Nat)`s2 =>> (Disjoint%(s1, s2) Implies% Disjoint%(s2, s1)) :
    toImplies% { Disjoint%(s1, s2)`h =>> Disjoint%(s2, s1) :
      disjointSym(h)
    }
  };

unit
