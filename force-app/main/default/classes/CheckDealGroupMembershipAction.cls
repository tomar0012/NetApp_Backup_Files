/**
 * Agent action: checks which existing opportunities can be added to or removed from a Deal Group. Changes nothing.
 */
public with sharing class CheckDealGroupMembershipAction {
    public class Request {
        @InvocableVariable(required=true label='Operation' description='Add (link existing opportunities to the Deal Group) or Remove (take them out of the Deal Group).')
        public String operation;

        @InvocableVariable(required=true label='Deal Group Id' description='The confirmed Deal Group Id, e.g. DG-12345.')
        public String dealGroupId;

        @InvocableVariable(
            required=true
            label='Opportunities'
            description='The opportunities the seller named, separated by semicolons, e.g. "TCS; Amazon". Use opportunity names, account names or record Ids exactly as the seller gave them.'
        )
        public String opportunities;

        @InvocableVariable(label='Replacement Primary' description='Remove only: the opportunity the seller chose as the new primary driver when the current primary driver is removed.')
        public String replacementPrimary;
    }

    public class Response {
        @InvocableVariable(label='Ready' description='True when every requested opportunity can be changed and nothing else is needed. Still ask the seller to confirm before calling the link or remove action.')
        public Boolean ready;

        @InvocableVariable(label='Eligible Count' description='How many of the requested opportunities can be changed.')
        public Integer eligibleCount;

        @InvocableVariable(label='Requested Count' description='How many opportunities were requested.')
        public Integer requestedCount;

        @InvocableVariable(label='Eligible Opportunities' description='Semicolon-separated record Ids of the opportunities that can be changed. Pass this unchanged to the link or remove action after the seller confirms.')
        public String eligibleOpportunityIds;

        @InvocableVariable(label='Eligible Opportunity Names' description='Names of the opportunities that can be changed.')
        public String eligibleOpportunityNames;

        @InvocableVariable(label='Not Eligible Names' description='Names of the opportunities that cannot be changed.')
        public String notEligibleNames;

        @InvocableVariable(label='Needs Replacement Primary' description='True when the primary driver is being removed and the seller must choose the new primary driver from Replacement Options.')
        public Boolean needsReplacementPrimary;

        @InvocableVariable(label='Replacement Options' description='Opportunities that can become the new primary driver.')
        public String replacementOptions;

        @InvocableVariable(label='Replacement Primary Id' description='Record Id of the chosen replacement primary driver, to pass to the remove action.')
        public String replacementPrimaryId;

        @InvocableVariable(label='Summary' description='The Deal Group (with its active status) and, for each requested opportunity, whether it can be changed and why not (including the conflicting Deal Group and its opportunities). Explain this to the seller.')
        public String summary;
    }

    @InvocableMethod(
        label='Check Deal Group Membership'
        description='Before linking existing opportunities to a Deal Group or removing them, checks that the Deal Group is active (no Closed Won opportunity; an inactive Deal Group is frozen for add and remove) and checks each opportunity: same DP account, open (not Closed Won or Closed Lost), not in another Deal Group, owned by the seller, and only one primary driver per group. Changes nothing.'
    )
    public static List<Response> check(List<Request> requests) {
        List<Response> responses = new List<Response>();
        for (Request req : requests) {
            DealGroupMembershipService.MembershipCheck mc = DealGroupMembershipService.check(
                req.operation,
                req.dealGroupId,
                splitReferences(req.opportunities),
                req.replacementPrimary
            );
            responses.add(toResponse(mc));
        }
        return responses;
    }

    public static Response toResponse(DealGroupMembershipService.MembershipCheck mc) {
        Response res = new Response();
        List<String> ids = new List<String>();
        List<String> names = new List<String>();
        List<String> notEligible = new List<String>();
        for (DealGroupMembershipService.Candidate c : mc.candidates) {
            if (c.eligible) {
                ids.add(c.opp.Id);
                names.add(c.opp.Name);
            } else {
                notEligible.add(c.opp != null ? c.opp.Name : c.reference);
            }
        }
        List<String> options = new List<String>();
        for (Opportunity o : mc.replacementOptions) {
            options.add(o.Name);
        }
        res.ready = mc.isReady();
        res.eligibleCount = mc.groupErrors.isEmpty() ? ids.size() : 0;
        res.requestedCount = mc.candidates.size();
        res.eligibleOpportunityIds = mc.groupErrors.isEmpty() ? String.join(ids, ';') : '';
        res.eligibleOpportunityNames = mc.groupErrors.isEmpty() ? String.join(names, ', ') : '';
        res.notEligibleNames = String.join(notEligible, ', ');
        res.needsReplacementPrimary = mc.needsReplacementPrimary;
        res.replacementOptions = String.join(options, ', ');
        res.replacementPrimaryId = mc.replacementPrimary?.Id;
        res.summary = mc.summaryText();
        return res;
    }

    public static List<String> splitReferences(String value) {
        List<String> refs = new List<String>();
        if (String.isBlank(value)) {
            return refs;
        }
        for (String part : value.split('[;\\n]')) {
            if (String.isNotBlank(part)) {
                refs.add(part.trim());
            }
        }
        return refs;
    }
}