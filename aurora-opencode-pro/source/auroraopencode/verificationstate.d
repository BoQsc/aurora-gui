module auroraopencode.verificationstate;

import auroraopencode.core : ChatSession;
import auroraopencode.taskpolicy : verificationCoverage,requiredEvidence,satisfiesEvidence;
import auroraopencode.executioncontrol : executionState;

/// The saved status is a projection of current evidence, not an independent
/// verification obligation. A checkout epoch can change without any declared
/// checker input changing (restart, probe output, documentation or another job).
/// Both execution owners reconcile that projection before deciding what to do.
bool reconcileTaskVerification(ref ChatSession session,string currentScope="")
{
    const previousStatus=session.verificationStatus;
    const previousScope=session.verificationScope;
    if(currentScope.length)
    {
        if(session.verificationStatus=="passed" && session.verificationScope!=currentScope)
            session.verificationStatus="required";
        session.verificationScope=currentScope;
    }
    if((session.verificationStatus=="required" || session.verificationStatus=="failed" || session.verificationStatus=="passed") &&
        session.verificationScope.length)
    {
        const coverage=verificationCoverage(session);
        // Coverage revalidates recipe identity, checkout, actual input hashes,
        // later contradictory user evidence and subsequent checker failures.
        // Named failed invocations remain independent, binding obligations.
        if(coverage.length>7 && satisfiesEvidence(coverage,requiredEvidence(session)))
            session.verificationStatus=executionState(session).pendingChecks.length?"required":"passed";
        else if(session.verificationStatus=="passed")
        {
            // Explicit input hashes also detect external edits that did not
            // pass through this process's workspace-generation counter.
            import auroraopencode.taskflow : taskMessagePath;
            import auroraopencode.recipeevidence : RecipeEvidenceCache;
            RecipeEvidenceCache receipts;
            foreach_reverse(index;taskMessagePath(session))
                if(!session.messages[index].failed && receipts.key(session.messages[index]).length)
                {session.verificationStatus="required";break;}
        }
    }
    if(session.verificationStatus=="required" && previousStatus=="passed" &&
        session.taskStatus!="waiting_input" && session.taskStatus!="waiting_dependency")
        session.taskStatus="active";
    return previousStatus!=session.verificationStatus || previousScope!=session.verificationScope;
}
