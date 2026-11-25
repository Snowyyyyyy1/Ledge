#include "ClickPolicy.h"
#include <cstdio>
#include <initializer_list>
using namespace ledge::taskbarhook;
int main() {
    int failed=0;
    const auto check=[&](bool value){if(!value)++failed;};
    check(eligibleClick(0,1,0,1,false,false));
    check(eligibleClick(0,1,10,11,false,false));
    for(int a=-1;a<=7;++a) if(a!=0) check(!eligibleClick(a,1,0,1,false,false));
    for(int g=-1;g<=4;++g) if(g!=1 && g!=3) check(!eligibleClick(0,g,0,1,false,false));
    check(!eligibleClick(0,1,-1,1,false,false));
    check(!eligibleClick(0,1,0,1,true,false));
    check(!eligibleClick(0,1,0,1,false,true));
    check(eligibleClick(0,3,0,1,false,false));
    for(int type : {1,3}) {
        for(int count : {-1,0,1,2,3}) {
            for(int index=-1;index<=count+1;++index) {
                const bool expected=count>0 && index>=0 && index<count &&
                                    (type==1 || count==1);
                check(eligibleClick(0,type,index,count,false,false)==expected);
            }
        }
        for(int action=-1;action<=7;++action)
            if(action!=0) check(!eligibleClick(action,type,0,1,false,false));
        check(!eligibleClick(0,type,0,1,true,false));
        check(!eligibleClick(0,type,0,1,false,true));
    }
    check(!suppressOriginal(Decision::passThrough));
    check(suppressOriginal(Decision::committed));
    std::printf("click policy: %s\n",failed?"FAIL":"PASS");
    return failed?1:0;
}
