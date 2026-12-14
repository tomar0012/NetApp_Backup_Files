/**
 * Agent action: duplicate / conflict check. Lists opportunities on the account that already belong to a Deal Group.
 */
public with sharing class CheckExistingDealGroupsAction {
    public class Request {
        @InvocableVariable(required=true label='Account' description='Account (DP account) name or Account Id the seller is creating the deal for.')
        public String account;
    }

    public class Response {
        @InvocableVariable(label='Account Found' description='True when exactly one matching account was found.')
        public Boolean accountFound;

        @InvocableVariable(label='Account Id' description='Id of the matched account.')
        public String accountId;

        @InvocableVariable(label='Has Existing Deal Groups' description='True when the account already has opportunities with a Deal Group Id. The agent must show them and ask the seller how to proceed before creating anything.')
        public Boolean hasExistingDealGroups;

        @InvocableVariable(label='Existing Deal Group Ids' description='Comma-separated Deal Group Ids found on the account.')
        public String dealGroupIds;

        @InvocableVariable(label='Summary' description='Plain-language summary of the existing Deal Groups and their opportunities (owner and stage included), or why the account could not be matched.')
        public String summary;

        @InvocableVariable(label='Candidate Account Ids' description='When several accounts match: their record Ids, semicolon-separated, in the same order as the numbered options in Summary. Never show them; when the seller picks option n, use the nth Id as the account.')
        public String candidateAccountIds;
    }

    @InvocableMethod(
        label='Check Existing Deal Groups'
        description='Before creating a new multi-opportunity deal, searches the account for opportunities that already have a Deal Group Id so the seller can decide whether the new request is a duplicate or belongs to an existing Deal Group.'
    )
    public static List<Response> check(List<Request> requests) {
        List<Response> responses = new List<Response>();
        for (Request req : requests) {
            DealOpportunityService.ExistingDealGroupResult found = DealOpportunityService.findExistingDealGroups(req.account);
            Response res = new Response();
            res.accountFound = found.account != null;
            res.hasExistingDealGroups = false;

            if (found.account == null) {
                if (found.accountCandidates.isEmpty()) {
                    res.summary = 'No account found for "' + req.account + '" that you have access to. Ask the seller to confirm the account name.';
                } else {
                    // Same or similar names: each option carries the details the seller can tell them apart by.
                    List<String> options = new List<String>();
                    List<String> ids = new List<String>();
                    Integer n = 1;
                    for (String line : DealOpportunityService.describeAccounts(found.accountCandidates)) {
                        options.add(n++ + '. ' + line);
                    }
                    for (Account a : found.accountCandidates) {
                        ids.add(a.Id);
                    }
                    res.candidateAccountIds = String.join(ids, ';');
                    res.summary = 'More than one account matches "' + req.account + '":\n' + String.join(options, '\n') +
                        '\nAsk the seller which one.';
                }
                responses.add(res);
                continue;
            }

            res.accountId = found.account.Id;
            if (found.oppsByDealGroup.isEmpty()) {
                res.summary = 'No existing Deal Groups found on account ' + found.account.Name + '. Safe to create a new Deal Group.' +
                    ungroupedText(found.account.Id);
                responses.add(res);
                continue;
            }

            res.hasExistingDealGroups = true;
            res.dealGroupIds = String.join(new List<String>(found.oppsByDealGroup.keySet()), ', ');
            // Closed opportunities and other owners are normal in a Deal Group; they are shown for information only.
            List<String> lines = new List<String>();
            Id me = UserInfo.getUserId();
            for (String dealGroupId : found.oppsByDealGroup.keySet()) {
                lines.add('');
                lines.add('**' + dealGroupId + '**');
                for (Opportunity opp : found.oppsByDealGroup.get(dealGroupId)) {
                    lines.add(
                        '  - ' + DealOpportunityService.recordLink(opp.Id, opp.Name) + (opp.Is_Primary_Driver__c ? ' (primary driver)' : '') +
                        ' | Close date: ' + String.valueOf(opp.CloseDate) + (opp.IsClosed ? ' | ' + opp.StageName : '') +
                        (opp.OwnerId != me ? ' | Owner: ' + opp.Owner?.Name : '')
                    );
                }
            }
            lines.add(0, 'Account ' + found.account.Name + ' already has ' + found.oppsByDealGroup.size() + ' Deal Group(s):');
            res.summary = String.join(lines, '\n');
            responses.add(res);
        }
        return responses;
    }

    /**
     * The seller's open opportunities on the account that are not in any Deal Group yet. Any of them can become the
     * primary driver of the new Deal Group instead of creating a new primary opportunity.
     */
    private static String ungroupedText(Id accountId) {
        Id me = UserInfo.getUserId();
        List<String> lines = new List<String>();
        for (Opportunity o : [
            SELECT Id, Name, CloseDate
            FROM Opportunity
            WHERE AccountId = :accountId AND IsClosed = FALSE AND Deal_Group_Id__c = NULL AND OwnerId = :me
            WITH USER_MODE
            ORDER BY CloseDate
            LIMIT 20
        ]) {
            lines.add('  - ' + DealOpportunityService.recordLink(o.Id, o.Name) + ' | Close date: ' + String.valueOf(o.CloseDate));
        }
        if (lines.isEmpty()) {
            return '';
        }
        return '\nYour open opportunities on this account that are not in a Deal Group yet:\n' + String.join(lines, '\n') +
            '\nOffer the seller to make one of them the primary driver of the new Deal Group (existingPrimaryOpportunity) ' +
            'instead of creating a new primary opportunity.';
    }
}