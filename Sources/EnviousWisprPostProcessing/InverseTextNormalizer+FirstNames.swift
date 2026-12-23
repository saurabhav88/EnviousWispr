import Foundation

extension InverseTextNormalizer {
  /// First names, lower case. The spoken-email rules ask it one question: is this word a person?
  ///
  /// The first block holds names that are also ordinary English words. The English route counts a
  /// word that is not ordinary English as a possible name anyway, so the other blocks are for the
  /// other languages, for a surname that is an ordinary word ("John Smith"), and for small letters.
  /// A name that is mostly another word in a sentence ("said", "long", "young") stays out.
  static let firstNames: Set<String> = wordSet(
    """
    john mark bill will sue tom sam mike jack rose grace may april june frank rob pat jerry ruth
    jimmy bob nick drew grant dean chase hope faith joy dawn eve iris ivy lily daisy violet heather
    holly penny ginger pearl ruby amber jade crystal victor max rich art gene ray jay guy lance
    miles wade glen dale brad chip clay cliff colt dick don ernest harry jean josh ken lee louis
    martin mason parker peter porter robin rusty sandy scott skip smith stew stu terry tony wally
    warren woody amir anna ariel barney ben benjamin beth billy bobby bonnie brandy brent carl carol
    carter charlie christian christie chuck clarence cole curt deb donna earl eddy fletcher franklin
    fritz ginny graham hank hazel hector henry herb hunter jane jess jill johnny kelly kelvin kent
    kitty kris kyle laurel marc marcel maria matt mick mickey milo molly morris nancy patty perry
    randy rick rod roger roman sally sheila sonny spencer tammy ted timothy victoria willie
    aaron abigail adam adrian agnes aidan alan albert alex alexander alexandra alexis alfred alice
    alicia alison allison alyssa amanda amelia amy andrea andrew andy angela angus anita annabelle
    anne annie anthony antonia archie arthur ashley audrey austin barbara beatrice becky bernard
    bertha bethany beverly blake brandon brenda brian bridget brittany brooke bruce bryan caitlin
    caleb calvin cameron camilla caroline carolyn catherine cathy cecilia charles charlotte chelsea
    cheryl chloe chris christina christine christopher cindy claire clara clark claudia clive colin
    colleen connor constance courtney craig cynthia damian daniel danielle danny darren dave david
    deborah debra denise dennis derek diana diane dominic donald dorothy douglas duncan dustin dylan
    ed eddie edgar edith edmund edward edwin eileen elaine eleanor elena eli elijah elizabeth ella
    ellen ellie elliot emily emma eric erica erik erin ethan eugene evan evelyn felicity felix fiona
    florence frances francis fred freddie frederick gabriel gareth gary gavin geoff geoffrey george
    georgia gerald geraldine gerard gilbert gillian gina glenn gloria gordon greg gregory gwen
    hannah harold harriet harrison harvey hayley helen hilary howard hugh hugo ian ingrid irene
    isaac isabel isabella isabelle isla jackie jackson jacob jacqueline jake james jamie janet
    janice jason jasmine jeff jeffrey jenna jennifer jenny jeremy jesse jessica jim jo joan joanna
    joanne jodie joe joel joey johanna jon jonathan jordan jose joseph josephine joshua joyce juan
    judith judy julia julian julie juliet justin kaitlyn karen kate katherine kathleen kathryn kathy
    katie keith kenneth kerry kevin kieran kim kimberly kirsten kristen kristin kurt laura lauren
    laurence lawrence leah leo leon leonard leslie lewis liam lillian linda lindsay lisa liz lloyd
    logan lois lorraine louise lucas lucy luke lydia lynn madeleine madison maggie malcolm marcus
    margaret margot marianne marie marilyn marion marjorie martha marvin matthew maureen maurice
    maxine megan melanie melissa meredith mia michael michelle mildred miranda miriam mitchell
    monica muriel naomi natalie natasha nathan nathaniel neil nicholas nicola nicole nigel noah noel
    nora norma norman oliver olivia oscar owen paige pamela patricia patrick paul paula pauline
    penelope percy pete philip phillip phoebe phyllis priscilla quentin rachel ralph raymond rebecca
    reginald rhys richard ricky riley rita robert roberta robyn rodney roland ronald ronnie rory
    rosemary ross rowan roy rupert russell ryan sabrina samantha samuel sara sarah sean sebastian
    seth shannon sharon shaun shirley sidney simon sophia sophie stacey stacy stanley stella
    stephanie stephen steve steven stewart stuart susan suzanne sylvia tamara tanya tara taylor
    terence teresa theodore theresa thomas tiffany tim tina toby todd tracey tracy travis trevor
    tyler ursula valerie vanessa vera vernon veronica vicky vincent virginia vivian walter wanda
    wayne wendy wesley whitney wilfred william wyatt yvonne zachary zoe
    achim alexandre alfons andreas anja anke annegret annette annika antje armin arne astrid axel
    bastian beate benedikt bernd bernhard birgit bjarne björn bjorn bodo brigitte britta carsten
    christa christoph claus cornelia corinna dagmar daniela detlef dieter dietmar dirk doris
    eberhard elfriede elke emil erika erwin eva fabian ferdinand florian frauke friedrich friederike
    gabriele georg gerd gerda gerhard gisela gregor günter günther guenther gunnar hanna hannelore
    hannes hans harald hartmut hedwig heide heidi heiko heike heiner heinrich heinz helga helmut
    henning henrike herbert hermann hildegard holger ilse ines inge ingo irmgard jakob jana jens
    joachim jochen johann johannes jonas jörg joerg jörn judit jürgen juergen jutta kai karin karl
    karsten kaspar katharina katja katrin kerstin klaas klaus konrad konstantin kristina lars leonie
    lena lennart lina lothar ludwig lukas lutz maike manfred manuela mareike margarete margit marius
    markus marlene marta martina mathias matthias maximilian maximillian meike mirko monika moritz
    nadine nadja niklas niko nils norbert olaf ole otto petra philipp rainer ralf reiner reinhard
    reinhold renate rolf rudolf rüdiger sabine sascha sandra sigrid silke silvia sonja stefan
    stefanie steffen svenja sven tanja thilo thorsten tilman tobias torsten ulf uli ulrich ulrike
    uta uwe veit viktor volker werner wiebke wilhelm wilma winfried wolfgang yannick anouk bart bas
    bram daan eline femke frits geert gerrit gijs hanneke henk jaap jeroen jesper jolanda joost
    joris jurgen kees koen laurens lieke lotte maarten marijke marieke marjolein martijn mieke niels
    noor pieter pim renske rik roel ruben rutger ruud saskia sanne stijn sjoerd tess thijs teun tijs
    wouter wim willem aksel anders anneli arvid asbjørn birgitte einar eirik elin elsa espen freja
    frida fredrik geir gustav håkan hakan halvor henrik håvard ida inger ivar jarle johan jørgen
    jorgen jukka kaisa kari kjell kristian kristoffer lasse leif linnea linnéa magnus maja malin
    marit matti mikael mikko mette morten nina oskar pekka pernille rasmus sanna signe sigurd siri
    sofie solveig søren soren stig svein tapio terje tommi torbjørn trond tuomas ulla vidar viggo
    adriana agustín agustin alba alberto alejandra alejandro alfonso alfredo álvaro alvaro amparo
    ana andrés andres ángel ángela antonio araceli arturo beatriz begoña benito blanca bruno camila
    carla carlos carmen carolina catalina cecília césar cesar claudio concepción cristian cristina
    cristóbal diego dolores eduardo emilia emilio enrique ernesto esperanza esteban estefanía
    federico felipe fernanda fernando francisca francisco gabriela gerardo germán gonzalo graciela
    guadalupe guillermo gustavo héctor horacio ignacio inés ismael iván ivan jaime javier jesús
    jesus joaquín joaquin jorge josé josefa juana julián julio leandro leonardo leticia lorena
    lorenzo lourdes lucía lucia luis luisa manuel marcela marcelo marcos margarita maría mariana
    mariano maribel marina mario marisol martín mateo matías matias mauricio mercedes miguel mónica
    montserrat natalia nicolás nicolas noelia nuria óscar pablo paloma paola patricio paz pedro
    pilar rafael ramón ramon raquel raúl raul ricardo roberto rocío rodrigo rogelio rosa rosario
    rubén salvador santiago sebastián sergio sofía sofia soledad susana tomás tomas valentina
    valeria vicente víctor violeta xavier ximena yolanda afonso aline amélia andré andre antônio
    antónio augusto bernardo bianca caio cláudia cristiano davi débora diogo edson eliane emanuel
    everton fábio fabio fátima fatima filipa filipe flávia flávio gilberto giovana gonçalo guilherme
    heitor helena henrique igor inês isabela isadora ivone jaqueline joana joão joao josiane juliana
    júlia júlio larissa letícia lívia luana luciana luciano luís luiz luíza luiza madalena marcio
    márcio marcia márcia margarida mariane mateus maurício michele milena murilo natália nelson nuno
    otávio patrícia paulo priscila rafaela regina renan renata renato rogério rui sandro sílvia
    simone sônia tatiana telma thais thiago tiago vanda vânia vinícius vitor vítor wagner
    adèle adele agathe alain amélie amelie anaïs anais angélique antoine arnaud aurélie aurelie
    aurélien baptiste bastien béatrice benoît benoit bérénice bernadette bertrand camille cédric
    cedric céline celine chantal charlène christelle christophe clément clement clémence colette
    corinne damien delphine denis didier dominique édouard edouard élise elise élodie elodie emile
    émile émilie emilie emmanuel emmanuelle éric étienne etienne eugénie fabien fabrice fanny
    florent francine franck françois francois françoise francoise frédéric frederic gaël gaëlle
    gaston genevieve geneviève georges gérard ghislaine gilles guillaume henri hélène helene hervé
    herve jacques jeanne jérôme jerome joséphine julien juliette karine laetitia laurent laure léa
    lea léo lionel loïc loic luc lucie lucien ludovic manon margaux marguerite martine mathieu
    mathilde matthieu maxime mélanie mickaël mireille monique nadège nathalie noémie océane odile
    olivier pascal pascale patrice philippe pierre raphaël raphael régine rémi remi rené rene romain
    sandrine sébastien sebastien solange stéphane stephane stéphanie sylvain sylvie théo theo
    thérèse thibault thierry tristan valentin valérie véronique veronique virginie yann yves yvette
    alessandra alessandro alessia alessio angelo annalisa antonella arianna benedetta carlo carlotta
    caterina chiara cinzia corrado dario davide debora domenico donatella edoardo eleonora elisa
    elisabetta emanuela emanuele enrico enzo ettore fabiola fabrizio federica filippo flavio franca
    francesca francesco franco gaetano gennaro giacomo gianluca gianni giancarlo gianfranco giorgia
    giorgio giovanna giovanni giulia giulio giuliana giuseppe giuseppina graziella guido ilaria
    jacopo lorenza loredana luca ludovica luigi maddalena marcello marco margherita mariangela
    massimiliano massimo matteo mattia maurizio mauro michela nadia nicoletta ornella paolo patrizia
    piero pietro raffaele raffaella riccardo rocco romina rosanna rossella salvatore serena silvana
    simona stefania stefano tiziana tommaso umberto ugo valerio vincenzo vittoria vittorio viviana
    agata agnieszka aleksander aleksandra alicja andrzej aneta antoni artur bartek bartosz beata
    bogdan bożena cezary czesław daria dariusz dawid dominik dominika dorota edyta elżbieta elzbieta
    ewa ewelina filip franciszek grażyna grzegorz halina henryk hubert iga irena iwona izabela jacek
    jadwiga jakub jan janina janusz jarosław jaroslaw jerzy jolanta józef justyna kacper kamil
    kamila karol karolina katarzyna kasia kazimierz kinga klaudia krystian krystyna krzysztof leszek
    łukasz lukasz maciej magda magdalena małgorzata malgorzata marcin marek mariusz marzena mateusz
    michał michal mikołaj mirosław oliwia patryk paulina paweł pawel piotr przemysław przemek
    radosław rafał rafal ryszard sławomir stanisław stanislaw sylwia szymon tadeusz tomasz urszula
    wacław weronika wiesław wiktor wiktoria wioletta witold włodzimierz wojciech zbigniew zenon
    zofia zuzanna zygmunt aleš andrej bohumil božena dana eliška františek hana honza hynek ivana
    ivo iveta jaroslav jindřich jiří jiri jitka josef kateřina katerina klára klara kristýna lenka
    libor luboš luděk markéta marketa matěj michaela milan milada miloslav miloš miroslav nikola
    ondřej ondrej pavel pavla petr radek radka radim radoslav romana rostislav soňa stanislav štěpán
    stepan tereza tomáš vaclav václav věra veronika vít vladimír vladimir vladislav vojtěch zdeněk
    zdenek zuzana aleksei alexei alexey alina alla anastasia anatoly andrei andrey anton arkady
    artem boris bogdana dmitri dmitry dmytro egor ekaterina elizaveta evgeny evgenia galina gennady
    gleb grigory ilya inna irina kirill ksenia larisa leonid lidia ludmila lyudmila marat maksim
    mikhail nadezhda natalya nikita nikolai nikolay oksana oleg olena olga polina ruslan sergei
    sergey semyon serhiy snezhana svetlana taras tatyana timur valery vasily viktoria vitaly
    volodymyr yana yaroslav yegor yelena yulia yuri zinaida анна алла алексей александр александра
    алина анастасия анатолий андрей антон аркадий артём артем борис валентина валерий василий вера
    виктор виктория виталий владимир владислав галина геннадий глеб григорий дарья денис дмитрий
    евгений евгения егор екатерина елена елизавета иван игорь илья инна ирина кирилл константин
    ксения лариса леонид лидия людмила максим маргарита марина мария михаил надежда наталья наталия
    никита николай оксана олег ольга павел пётр петр полина роман руслан светлана семён сергей софия
    софья станислав татьяна тимур фёдор юлия юрий яна ярослав adrienn ágnes andrás attila balázs
    béla dóra endre erzsébet éva ferenc gábor gergely györgy ildikó istván jános józsef katalin
    kálmán károly krisztina lajos lászló laszlo levente márton máté mihály miklós noémi orsolya
    péter sándor szilvia tamás tibor viktória zoltán zoltan zsolt zsuzsa adina alexandru andreea
    camelia cătălin cosmin dragoș florin gheorghe ileana ioana ionuț ionut iulia laurențiu liviu
    mihaela mihai mircea nicoleta octavian ovidiu raluca răzvan razvan roxana silviu sorin ștefan
    teodora tudor vasile viorel vlad alexandros aristotelis christos despina dimitra dimitris eleni
    eirini evangelos giannis giorgos konstantinos kostas michalis nikos panagiotis spiros stavros
    thanasis vasilis yannis yiannis
    aarav aarti abhay abhijit abhilash abhinav abhishek adarsh aditi aditya ajay ajit akash akhil
    akshay aleem aman amar ambika amit amita amitabh amol amrita anand ananya anil aniket anirudh
    anisha anjali ankit ankita ankur anup anuj anuradha anurag anushka apoorva aravind archana arjun
    arnav arpit arti arun aruna arvind asha ashish ashok ashwin asif atul avinash ayesha ayush
    balaji bharat bhavana bhavesh bhavna chandan chandra chetan chitra deepa deepak deepika devika
    dhruv dilip dinesh divya farah faisal gaurav gautam gayatri geeta girish gopal govind hardik
    harish harsha hemant imran indira ishaan ishan ishita jagdish jatin jaya jayant jayesh jignesh
    jitendra jyoti kabir kailash kalpana kamal kamala karan karthik kartik kavita kavya ketan khushi
    kiran kishore komal krishna krishnan kunal lakshmi lalit lata laxmi madhav madhavi madhu madhuri
    mahesh mala manish manisha manju manoj meena meera meghna milind mohan mohit mukesh mukul murali
    nandini narayan narendra naresh naveen navin neel neelam neeraj neha nidhi nikhil nilesh nisha
    nishant nitin nitish pallavi pankaj parth pavan pawan pooja prabhakar pradeep prakash pranav
    prasad prashant prateek pratik praveen preeti prem priti priya priyanka puja pushpa radha
    radhika raghav raghu rahul raj rajan rajat rajeev rajendra rajesh rajiv rajkumar raju rakesh
    raman ramesh ranjan ranjit rashmi ravi ravindra reena rekha renu reshma ritesh ritu rohan rohini
    rohit roshni ruchi rupa sachin sagar sahil sakshi salman samir sandeep sangeeta sanjana sanjay
    sanjeev santosh sapna sarita satish saurabh savita seema shailesh shalini shankar shantanu
    sharad sharmila shashank sheetal shilpa shiv shivani shobha shreya shruti shubham shweta
    siddharth smita sneha sonali sonam sonia sonu srinivas subhash sudha sudhir suman sumit sunil
    sunita suraj surendra suresh surya sushil sushma swapnil swati tanmay tanvi tarun tejas trupti
    uday uma umesh usha vaibhav vandana varsha varun vasant venkat venkatesh vidya vijay vikas
    vikram vikrant vinay vinayak vineet vinod vipin vipul vishal vishnu vivek yash yogesh zain
    abdul abdullah abdulrahman adel ahmad ahmed aisha ali alia amal amani amina amr ayman aziz
    bashar bilal dina ebrahim eman emad fadi fahad farid farida faris fatma habib hala hamad hamid
    hamza hanan hani haroon hasan hassan heba hisham huda hussain hussein ibrahim ibtisam idris iman
    ismail jamal jamila kareem karim khaled khalid khadija laila lamia layla leila leyla mahmoud
    malak malik mariam marwa marwan maryam mehdi mohamed mohammad mohammed mona mostafa muhammad
    mustafa nabil nada nasser nour omar osama rami rana rania rashid reem rima saad salem salim
    salma sami samira samia sana sayed selma shadi shireen sherif siham tahir talal tarek tariq
    walid waleed yasmin yasmine yasser younes youssef yousef yusuf zahra zainab zaid zeina zeinab
    ahmet arda aslı ayşe ayse aylin barış baris burak bülent burcu canan cem cenk ceren deniz derya
    ebru elif emine emir emre engin erdem esra eren fatih ferhat gizem gökhan gokhan gül halil
    hatice hülya hüseyin ilker ipek kaan kemal kerem levent mehmet melis merve mert metin murat
    nazlı nermin nur oguz oğuz okan onur orhan osman özge özgür pinar pınar selin serdar serkan
    sevgi sibel sinan şebnem tolga tuğba ufuk umut volkan yasemin yavuz zeynep arash avi avigail
    behnam dalia dariush eitan elham farhad hossein itai kian mehran moshe nasrin navid niloofar noa
    omid parisa reza roya sasan shahin shira shlomo soraya tal yael yaron yitzhak yosef zohar abena
    abiola adaeze adebayo ade amara ayodele babatunde chidi chinedu chioma chukwuemeka emeka folake
    ifeoma ikenna kwame kofi kwesi lerato naledi ngozi nkechi nnamdi oluwaseun olumide sipho tendai
    thabo thandiwe tunde uche wanjiru zanele
    akihiro akiko akira ayaka ayumi chihiro daisuke emi haruka haruki haruto hideo hiroshi hiroko
    hiroto junko kaori kazuki kazuo keiko keisuke kenji kenta kenichi mai makoto mariko masahiro
    masato mayumi megumi michiko midori mika misaki naoki naoko noriko reiko rika ryo ryota sakura
    satoshi shinji shota sota takahiro takashi takeshi takuya tatsuya tetsuya tomoko tomoya toshiro
    yamato yoko yoshiko yuka yuki yukiko yusuke yuta bao bo chen cheng feng haoran haoyu hui jia
    jianhua jiawei jing jun ling mei ming minh nguyen qiang qing rong shan siyu tao wei xia xiaoming
    xin xinyi xiu yan yifan ying yong yu yue yuxuan zhang zhen zihan ziyi eun haneul hye hyun jae ji
    jihoon jimin jin jisoo jiwoo joon kyung min minho minji minjun minsu seo seojun seung soo sunmi
    yejin yeon yoon youngho anh bich binh cuong duc duong giang hai hanh hieu hoa hoang huong huy
    khanh lan linh nam nga ngoc nhung phuong quang quynh thanh thao thi thu thuy tien trang trung
    tuan viet vinh xuan achmad agus aisyah andi ayu bambang budi citra dewi dian dwi eka fitri
    hendra indah intan joko maya putri putu ratna rizky siti slamet teguh wahyu wayan widodo yanti
    yudi
    abby aiden alfie alvin ann aoife arlo aubrey ava avery bella betty bradley callum carys cerys
    ciara clayton clifford clinton colton connie conor cooper dan darrell darryl daryl debbie declan
    deepti dianne dwayne dwight easton eoin euan everly evie ezra finley floyd freya gail gethin
    glenda grayson hailey hamish harper herman ira irving irwin jared jasper jayden jed jen jocelyn
    johnathan jolene jude julius kaitlin kaleb kara karla kasey katelyn kathi kaye kayla keisha
    kelley kelsey kendall kendra kenny kristy kurtis lachlan lana landon larry latoya laverne leann
    leanne lenora leroy levi lola loretta lori lorna louie luther lyle mabel mackenzie mandy margie
    marla marlon marsha mary matilda mattie maude mavis meg melvin merle minnie moses myra myrtle
    nelly nettie nevaeh niamh nikki nola nolan octavia oisin padraig pam paulette peggy phil poppy
    quinn reggie rena rhonda rochelle ron ronda rosie roxanne rudy sadie saoirse savannah scarlett
    seamus shane shari shawn sheldon shelley shelly sherman sherri sherry silas sinead siobhan
    skylar sonya sourabh stacie tabitha tamika tania tasha teddy teri terrance terrence tiffani
    tommy tonya tracie trina trisha tyrone tyson velma verna vicki vickie wallace wilbur willow
    winifred zach zane zoey
    """)
}
