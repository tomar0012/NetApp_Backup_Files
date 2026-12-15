/**
 * Agent action: links eligible existing opportunities to a Deal Group after the seller confirms.
 */
public with sharing class LinkOpportunitiesToDealGroupAction {
    public class Request {
        @InvocableVariable(required=true label='Deal Group Id' description='The confirmed Deal Group Id, e.g. DG-12345.')
        public String dealGroupId;

        @InvocableVariable(required=true label='Opportunity Ids' description='The Eligible Opportunities value returned by Check Deal Group Membership (semicolon-separated record Ids), unchanged.')
        public String opportunityIds;
    }

    public class Response {
        @InvocableVariable(label='Success' description='True when every opportunity was linked.')
        public Boolean success;

        @InvocableVariable(label='Message' description='What was linked, with clickable links, or why nothing was linked.')
        public String message;
    }

    @InvocableMethod(
        label='Link Opportunities To Deal Group'
        description='After the seller confirms, sets the Deal Group Id on the eligible existing opportunities. Re-checks eligibility first, including that the Deal Group is active (no Closed Won opportunity); links all or none. Call only after Check Deal Group Membership and seller confirmation.'
    )
    public static List<Response> link(List<Request> requests) {
        List<Response> responses = new List<Response>();
        for (Request req : requests) {
            DealGroupMembershipService.ChangeResult cr = DealGroupMembershipService.link(
                req.dealGroupId,
                CheckDealGroupMembershipAction.splitReferences(req.opportunityIds)
            );
            Response res = new Response();
            res.success = cr.success;
            if (cr.success) {
                List<String> links = new List<String>();
                for (Opportunity o : cr.changed) {
                    links.add('- ' + DealOpportunityService.recordLink(o.Id, o.Name));
                }
                res.message = 'Linked to Deal Group ' + cr.check.dealGroupId + ':\n' + String.join(links, '\n');
            } else {
                res.message = cr.message;
            }
            responses.add(res);
        }
        return responses;
    }
}