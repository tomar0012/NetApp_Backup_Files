/**
 * Agent action: finds existing Deal Groups by Deal Group Id, deal name, opportunity name or account.
 */
public with sharing class FindDealGroupAction {
    public class Request {
        @InvocableVariable(
            required=true
            label='Search Text'
            description='What the seller gave to identify the Deal Group: a Deal Group Id (DG-12345), the deal name (deal name and Deal Group are the same thing), the name of an opportunity in the group, or the DP account name.'
        )
        public String searchText;
    }

    public class Response {
        @InvocableVariable(label='Found' description='True when at least one Deal Group was found.')
        public Boolean found;

        @InvocableVariable(label='Group Count' description='Number of Deal Groups found. More than one: ask the seller which one.')
        public Integer groupCount;

        @InvocableVariable(label='Deal Group Ids' description='Comma-separated Deal Group Ids found.')
        public String dealGroupIds;

        @InvocableVariable(label='Summary' description='Each Deal Group with its account, primary driver and opportunities (stage, close date, owner) as clickable links. Show this and ask the seller to confirm the Deal Group before any change.')
        public String summary;
    }

    @InvocableMethod(
        label='Find Deal Group'
        description='Finds an existing multi-opportunity Deal Group by Deal Group Id, deal name, an opportunity already in the group, or the account, and shows its opportunities and primary driver.'
    )
    public static List<Response> find(List<Request> requests) {
        List<Response> responses = new List<Response>();
        for (Request req : requests) {
            DealGroupMembershipService.FindResult fr = DealGroupMembershipService.find(req.searchText);
            Response res = new Response();
            res.found = !fr.groups.isEmpty();
            res.groupCount = fr.totalFound;
            List<String> ids = new List<String>();
            List<String> blocks = new List<String>();
            for (DealGroupMembershipService.DealGroup g : fr.groups) {
                ids.add(g.dealGroupId);
                blocks.add(g.detailText());
            }
            res.dealGroupIds = String.join(ids, ', ');
            if (!res.found) {
                res.summary = fr.message;
            } else {
                String intro = fr.totalFound == 1 && fr.byDealGroupId
                    ? 'Found 1 Deal Group. The seller named it by its Deal Group Id, so do not ask them to confirm or choose it again.'
                    : fr.totalFound == 1
                    ? 'Found 1 Deal Group. Ask the seller to confirm it is the right one.'
                    : 'Found ' + fr.totalFound + ' Deal Groups' + (fr.totalFound > fr.groups.size() ? ' (showing ' + fr.groups.size() + ')' : '') +
                        '. Ask the seller which one they mean.';
                res.summary = intro + '\n\n' + String.join(blocks, '\n\n');
            }
            responses.add(res);
        }
        return responses;
    }
}