/**
 * Agent action: removes opportunities from a Deal Group after the seller confirms. Never deletes a record.
 */
public with sharing class RemoveOpportunitiesFromDealGroupAction {
    public class Request {
        @InvocableVariable(required=true label='Deal Group Id' description='The confirmed Deal Group Id, e.g. DG-12345.')
        public String dealGroupId;

        @InvocableVariable(required=true label='Opportunity Ids' description='The Eligible Opportunities value returned by Check Deal Group Membership with operation Remove (semicolon-separated record Ids), unchanged.')
        public String opportunityIds;

        @InvocableVariable(label='Replacement Primary Id' description='Required when the primary driver is removed: the Replacement Primary Id returned by Check Deal Group Membership after the seller chose the new primary driver.')
        public String replacementPrimaryId;
    }

    public class Response {
        @InvocableVariable(label='Success' description='True when every opportunity was removed from the Deal Group.')
        public Boolean success;

        @InvocableVariable(label='Message' description='What was removed and the new primary driver, with clickable links, or why nothing was removed.')
        public String message;
    }

    @InvocableMethod(
        label='Remove Opportunities From Deal Group'
        description='After the seller confirms, clears the Deal Group Id on the opportunities (the records are kept, never deleted). Re-checks eligibility first, including that the Deal Group is active (no Closed Won opportunity). When the primary driver is removed, the chosen replacement becomes the primary driver. Removes all or none.'
    )
    public static List<Response> remove(List<Request> requests) {
        List<Response> responses = new List<Response>();
        for (Request req : requests) {
            DealGroupMembershipService.ChangeResult cr = DealGroupMembershipService.remove(
                req.dealGroupId,
                CheckDealGroupMembershipAction.splitReferences(req.opportunityIds),
                req.replacementPrimaryId
            );
            Response res = new Response();
            res.success = cr.success;
            if (cr.success) {
                List<String> links = new List<String>();
                for (Opportunity o : cr.changed) {
                    links.add('- ' + DealOpportunityService.recordLink(o.Id, o.Name));
                }
                res.message = 'Removed from Deal Group ' + cr.check.dealGroupId + ' (the opportunities are kept, not deleted):\n' +
                    String.join(links, '\n');
                if (cr.check.replacementPrimary != null) {
                    res.message += '\nNew primary driver: ' +
                        DealOpportunityService.recordLink(cr.check.replacementPrimary.Id, cr.check.replacementPrimary.Name);
                }
            } else {
                res.message = cr.message;
            }
            responses.add(res);
        }
        return responses;
    }
}