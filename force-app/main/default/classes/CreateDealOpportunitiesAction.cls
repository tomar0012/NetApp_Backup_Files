/**
 * Agent action: creates all opportunities of a deal in one transaction and links them with a unique Deal Group Id.
 */
public with sharing class CreateDealOpportunitiesAction {
    public class Request {
        @InvocableVariable(required=true label='Deal Payload JSON' description='The Resolved Payload JSON returned by Validate Deal Opportunities.')
        public String payloadJson;
    }

    public class Response {
        @InvocableVariable(label='Success' description='True when all opportunities were created.')
        public Boolean success;

        @InvocableVariable(label='Deal Group Id' description='The DG-XXXXX Deal Group Id stamped on every created opportunity.')
        public String dealGroupId;

        @InvocableVariable(label='Summary' description='Plain-language result listing the created opportunities, or why nothing was created.')
        public String summary;

        @InvocableVariable(label='Opportunity Links' description='Markdown links to the created opportunities. Show these to the seller instead of record Ids.')
        public String opportunityLinks;
    }

    @InvocableMethod(
        label='Create Deal Opportunities'
        description='Creates all opportunities of a multi-opportunity Customer Deal after the seller confirms the preview. Re-validates first, inserts all-or-nothing, and stamps one unique Deal Group Id and the primary driver flag.'
    )
    public static List<Response> create(List<Request> requests) {
        List<Response> responses = new List<Response>();
        for (Request req : requests) {
            Response res = new Response();
            Savepoint sp = Database.setSavepoint();
            DealOpportunityService.CreateResult cr;
            try {
                cr = DealOpportunityService.createDeal(req.payloadJson);
            } catch (Exception e) {
                Database.rollback(sp);
                cr = new DealOpportunityService.CreateResult();
                cr.errorMessage = 'Nothing was created: ' + e.getMessage();
            }
            res.success = cr.success;
            res.dealGroupId = cr.dealGroupId;

            if (!cr.success) {
                List<String> lines = new List<String>{ cr.errorMessage };
                if (cr.validation != null && !cr.validation.errors.isEmpty()) {
                    lines.add(DealOpportunityService.issuesToText(cr.validation.errors));
                }
                res.summary = String.join(lines, '\n');
                responses.add(res);
                continue;
            }

            List<String> links = new List<String>();
            List<String> lines = new List<String>{
                cr.created.isEmpty()
                    ? 'Created Deal Group ' + cr.dealGroupId + ' from your existing opportunity. No new opportunity was created (the name below is a clickable link):'
                    : 'Created ' + cr.created.size() + ' opportunities in Deal Group ' + cr.dealGroupId + ' (each name below is a clickable link):'
            };
            for (Opportunity opp : cr.created) {
                links.add(DealOpportunityService.recordLink(opp.Id, opp.Name));
                lines.add('- ' + DealOpportunityService.recordLink(opp.Id, opp.Name) + (opp.Is_Primary_Driver__c ? ' [PRIMARY DRIVER]' : ''));
            }
            if (cr.existingPrimary != null) {
                links.add(DealOpportunityService.recordLink(cr.existingPrimary.Id, cr.existingPrimary.Name));
                lines.add(
                    '- ' + DealOpportunityService.recordLink(cr.existingPrimary.Id, cr.existingPrimary.Name) +
                    ' (existing opportunity, now in this Deal Group) [PRIMARY DRIVER]'
                );
            }
            res.opportunityLinks = String.join(links, '\n');
            res.summary = String.join(lines, '\n');
            responses.add(res);
        }
        return responses;
    }
}